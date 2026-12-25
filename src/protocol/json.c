/*
 * JSON processing implementation.
 */

#include "json.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "../core/config.h"
#include "../utils/colors.h"
#include "../utils/logging.h"
#include "../utils/memory.h"
#include "cloudevents.h"
#include "validation.h"

char *cchd_generate_rfc3339_timestamp(void) {
  if (TIMESTAMP_BUFFER_SIZE < 32) {
    LOG_ERROR("Timestamp buffer size too small");
    return nullptr;
  }

  time_t now = time(nullptr);
  if (now == (time_t)-1) {
    LOG_ERROR("Failed to get current time");
    errno = EINVAL;
    return nullptr;
  }

  struct tm tm_buf;
  struct tm *tm_info = gmtime_r(&now, &tm_buf);
  if (tm_info == nullptr) {
    LOG_ERROR("gmtime_r failed for timestamp %ld", (long)now);
    errno = EINVAL;
    return nullptr;
  }

  char *timestamp = cchd_secure_malloc(TIMESTAMP_BUFFER_SIZE);
  if (timestamp == nullptr) {
    return nullptr;
  }

  // Format timestamp according to RFC 3339
  if (strftime(timestamp, TIMESTAMP_BUFFER_SIZE, "%Y-%m-%dT%H:%M:%SZ",
               tm_info) == 0) {
    cchd_secure_free(timestamp, TIMESTAMP_BUFFER_SIZE);
    return NULL;
  }

  return timestamp;
}

char *cchd_process_input_to_protocol(const char *input_json_string,
                                     const cchd_config_t *config) {
  if (input_json_string == NULL || strlen(input_json_string) == 0) {
    LOG_ERROR("Invalid input JSON string");
    return NULL;
  }

  yyjson_read_err err;
  memset(&err, 0, sizeof(err));
  yyjson_doc *input_json_document = yyjson_read_opts(
      (char *)input_json_string, strlen(input_json_string), 0, NULL, &err);

  if (input_json_document == NULL) {
    if (!cchd_config_is_quiet(config) && !cchd_config_is_json_output(config)) {
      const char *red = cchd_use_colors(config) ? COLOR_RED : "";
      const char *yellow = cchd_use_colors(config) ? COLOR_YELLOW : "";
      const char *reset = cchd_use_colors(config) ? COLOR_RESET : "";

      fprintf(stderr,
              "\n%sFailed to parse input JSON at position %zu: %s%s\n\n", red,
              err.pos, err.msg, reset);
      fprintf(stderr, "Common JSON issues:\n");
      fprintf(stderr, "  • Missing quotes around strings\n");
      fprintf(stderr, "  • Trailing commas\n");
      fprintf(stderr, "  • Unescaped special characters\n\n");
      fprintf(stderr, "Example of valid input:\n");
      fprintf(stderr,
              "  %secho "
              "'{\"hook_event_name\":\"PreToolUse\",\"session_id\":\"abc123\"}'"
              " | cchd%s\n\n",
              yellow, reset);
      fprintf(stderr, "You can validate your JSON at https://jsonlint.com/\n");
    }
    return NULL;
  }

  // Validate required hook fields
  yyjson_val *input_root = yyjson_doc_get_root(input_json_document);
  if (!cchd_validate_hook_event_fields(input_root, config)) {
    yyjson_doc_free(input_json_document);
    return NULL;
  }

  // Transform to CloudEvents format
  yyjson_mut_doc *protocol_json_document =
      cchd_transform_to_cloudevents(input_json_document);
  yyjson_doc_free(input_json_document);

  if (protocol_json_document == NULL) {
    return NULL;
  }

  size_t json_len = 0;
  yyjson_write_err write_err;
  memset(&write_err, 0, sizeof(write_err));
  char *protocol_json_string = yyjson_mut_write_opts(
      protocol_json_document, YYJSON_WRITE_NOFLAG, NULL, &json_len, &write_err);
  yyjson_mut_doc_free(protocol_json_document);

  if (protocol_json_string == NULL) {
    return NULL;
  }

  // Copy to secure memory
  char *secure_json = cchd_secure_malloc(json_len + 1);
  if (secure_json == NULL) {
    free(protocol_json_string);
    return NULL;
  }
  memcpy(secure_json, protocol_json_string, json_len + 1);
  free(protocol_json_string);

  return secure_json;
}

static bool is_missing(yyjson_val *value) {
  return value == NULL || yyjson_is_null(value);
}

// Reads one decision field. A missing, null or empty value is no decision.
// Returns false for a value that cchd doesn't know.
static bool read_decision(yyjson_val *value, cchd_decision *decision) {
  *decision = CCHD_DECISION_ALLOW;
  if (is_missing(value) || yyjson_equals_str(value, "") ||
      yyjson_equals_str(value, "allow") ||
      yyjson_equals_str(value, "approve") ||
      yyjson_equals_str(value, "modify")) {
    return true;
  }
  if (yyjson_equals_str(value, "block") || yyjson_equals_str(value, "deny")) {
    *decision = CCHD_DECISION_BLOCK;
    return true;
  }
  if (yyjson_equals_str(value, "ask")) {
    *decision = CCHD_DECISION_ASK;
    return true;
  }
  return false;
}

// What an answer says, collected from all its fields.
typedef struct {
  cchd_decision decision;
  const char *reason;
  // False when something that looks like a decision is unknown, in the wrong
  // place, of the wrong type, or there twice.
  bool understood;
} reading_t;

// Reads every value of a decision field, because JSON may repeat a key.
static void read_decisions(yyjson_val *object, const char *name,
                           const char *reason_name, reading_t *reading) {
  const char *reason = yyjson_get_str(yyjson_obj_get(object, reason_name));
  size_t found = 0;
  yyjson_obj_iter iter;
  yyjson_obj_iter_init(object, &iter);
  for (yyjson_val *key; (key = yyjson_obj_iter_next(&iter)) != NULL;) {
    if (!yyjson_equals_str(key, name)) {
      continue;
    }
    cchd_decision decision;
    if (!read_decision(yyjson_obj_iter_get_val(key), &decision) ||
        ++found > 1) {
      reading->understood = false;
    }
    if (decision > reading->decision) {
      reading->decision = decision;
      reading->reason = reason;
    } else if (decision == reading->decision && reading->reason == NULL) {
      reading->reason = reason;
    }
  }
}

static void read_hook_specific_output(yyjson_val *specific,
                                      reading_t *reading) {
  // PreToolUse
  read_decisions(specific, "permissionDecision", "permissionDecisionReason",
                 reading);
  if (!is_missing(specific) && !yyjson_is_obj(specific)) {
    reading->understood = false;
  }

  // PermissionRequest
  size_t permissions = 0;
  yyjson_obj_iter iter;
  yyjson_obj_iter_init(specific, &iter);
  for (yyjson_val *key; (key = yyjson_obj_iter_next(&iter)) != NULL;) {
    yyjson_val *value = yyjson_obj_iter_get_val(key);
    if (yyjson_equals_str(key, "decision")) {
      read_decisions(value, "behavior", "message", reading);
      if ((!is_missing(value) && !yyjson_is_obj(value)) || ++permissions > 1) {
        reading->understood = false;
      }
    } else if (yyjson_equals_str(key, "behavior") && !is_missing(value)) {
      reading->understood = false;  // It belongs in decision.
    }
  }
}

static void read_answer(yyjson_val *root, reading_t *reading) {
  read_decisions(root, "decision", "reason", reading);

  size_t outputs = 0;
  size_t continues = 0;
  yyjson_obj_iter iter;
  yyjson_obj_iter_init(root, &iter);
  for (yyjson_val *key; (key = yyjson_obj_iter_next(&iter)) != NULL;) {
    yyjson_val *value = yyjson_obj_iter_get_val(key);
    if (yyjson_equals_str(key, "hookSpecificOutput")) {
      read_hook_specific_output(value, reading);
      outputs++;
    } else if (yyjson_equals_str(key, "continue")) {
      if (yyjson_is_false(value)) {
        reading->decision = CCHD_DECISION_STOP;
      } else if (!is_missing(value) && !yyjson_is_true(value)) {
        reading->understood = false;
      }
      continues++;
    } else if ((yyjson_equals_str(key, "permissionDecision") ||
                yyjson_equals_str(key, "behavior")) &&
               !is_missing(value)) {
      reading->understood = false;  // It belongs in hookSpecificOutput.
    }
  }
  if (outputs > 1 || continues > 1) {
    reading->understood = false;
  }

  const char *stop_reason = yyjson_get_str(yyjson_obj_get(root, "stopReason"));
  if (reading->decision == CCHD_DECISION_STOP && stop_reason != NULL) {
    reading->reason = stop_reason;
  }
}

static char *copy_json(yyjson_val *value) {
  char *json = yyjson_val_write(value, 0, NULL);
  char *copy = cchd_secure_strdup(json);
  free(json);
  return copy;
}

cchd_error cchd_process_server_response(const char *response_data,
                                        cchd_answer_t *answer) {
  CHECK_NULL(response_data, CCHD_ERROR_INVALID_ARG);
  CHECK_NULL(answer, CCHD_ERROR_INVALID_ARG);

  yyjson_doc *doc = yyjson_read(response_data, strlen(response_data), 0);
  if (doc == NULL) {
    return CCHD_ERROR_INVALID_JSON;
  }
  yyjson_val *root = yyjson_doc_get_root(doc);
  if (!yyjson_is_obj(root)) {
    yyjson_doc_free(doc);
    return CCHD_ERROR_SERVER_INVALID;
  }

  reading_t reading = {.understood = true};
  read_answer(root, &reading);

  // A mistake must not pass as "allow", but a clear "block" next to it still
  // counts.
  if (!reading.understood && reading.decision < CCHD_DECISION_BLOCK) {
    yyjson_doc_free(doc);
    return CCHD_ERROR_SERVER_INVALID;
  }

  answer->decision = reading.decision;
  answer->reason = cchd_secure_strdup(reading.reason);
  answer->suppress_output =
      yyjson_get_bool(yyjson_obj_get(root, "suppressOutput"));
  yyjson_val *modified = yyjson_obj_get(root, "modified_data");
  if (modified != NULL && yyjson_equals_str(yyjson_obj_get(root, "decision"), "modify")) {
    answer->modified_data = copy_json(modified);
  }

  yyjson_doc_free(doc);
  return CCHD_SUCCESS;
}

void cchd_answer_free(cchd_answer_t *answer) {
  if (answer == NULL) {
    return;
  }
  if (answer->reason != NULL) {
    cchd_secure_free(answer->reason, strlen(answer->reason) + 1);
  }
  if (answer->modified_data != NULL) {
    cchd_secure_free(answer->modified_data, strlen(answer->modified_data) + 1);
  }
  *answer = (cchd_answer_t){0};
}

char *cchd_hook_event_name(const char *input_json_string) {
  if (input_json_string == NULL) {
    return NULL;
  }
  yyjson_doc *doc =
      yyjson_read(input_json_string, strlen(input_json_string), 0);
  char *event_name = cchd_secure_strdup(yyjson_get_str(
      yyjson_obj_get(yyjson_doc_get_root(doc), "hook_event_name")));
  yyjson_doc_free(doc);
  return event_name;
}
