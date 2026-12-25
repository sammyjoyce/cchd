/*
 * Output handling implementation.
 */

#include "output.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../core/config.h"
#include "../utils/logging.h"

static bool event_is(const char *event_name, const char *expected) {
  return event_name != NULL && strcmp(event_name, expected) == 0;
}

bool cchd_block_keeps_claude_working(const char *event_name) {
  return event_is(event_name, "Stop") || event_is(event_name, "SubagentStop") ||
         event_is(event_name, "TaskCompleted") ||
         event_is(event_name, "TeammateIdle");
}

// "continue": false lets these events end the turn, so it must not exit with 2.
static bool stop_ends_turn(const char *event_name) {
  return event_is(event_name, "Stop") || event_is(event_name, "SubagentStop") ||
         event_is(event_name, "TeammateIdle");
}

static bool event_can_ask(const char *event_name) {
  return event_is(event_name, "PreToolUse") ||
         event_is(event_name, "PreModelSwitch");
}

static int32_t exit_code_for(cchd_decision decision, const char *event_name,
                             bool hook_json) {
  // Claude Code ignores exit code 2 on PermissionRequest and reads the JSON.
  if (hook_json && event_is(event_name, "PermissionRequest")) {
    return CCHD_SUCCESS;
  }
  switch (decision) {
  case CCHD_DECISION_ALLOW:
    return CCHD_SUCCESS;
  case CCHD_DECISION_ASK:
    // Without the JSON the question gets lost, and exit code 0 would allow.
    return hook_json && event_can_ask(event_name) ? CCHD_SUCCESS
                                                  : CCHD_ERROR_BLOCKED;
  case CCHD_DECISION_STOP:
    return stop_ends_turn(event_name) ? CCHD_SUCCESS : CCHD_ERROR_BLOCKED;
  case CCHD_DECISION_BLOCK:
    break;
  }
  return CCHD_ERROR_BLOCKED;
}

// Builds the JSON that Claude Code understands. NULL when out of memory.
static char *build_hook_json(const cchd_answer_t *answer,
                             const char *event_name, const char *reason) {
  yyjson_mut_doc *doc = yyjson_mut_doc_new(NULL);
  yyjson_mut_val *root = yyjson_mut_obj(doc);
  yyjson_mut_doc_set_root(doc, root);

  bool ok = root != NULL;
  if (answer->decision == CCHD_DECISION_STOP) {
    ok = ok && yyjson_mut_obj_add_bool(doc, root, "continue", false) &&
         yyjson_mut_obj_add_str(doc, root, "stopReason", reason);
  }

  const bool asks =
      answer->decision == CCHD_DECISION_ASK && event_can_ask(event_name);
  if (asks || event_is(event_name, "PreToolUse")) {
    yyjson_mut_val *specific =
        yyjson_mut_obj_add_obj(doc, root, "hookSpecificOutput");
    ok = ok &&
         yyjson_mut_obj_add_str(doc, specific, "hookEventName", event_name) &&
         yyjson_mut_obj_add_str(doc, specific, "permissionDecision",
                                asks ? "ask" : "deny") &&
         yyjson_mut_obj_add_str(doc, specific, "permissionDecisionReason",
                                reason);
  } else if (event_is(event_name, "PermissionRequest")) {
    yyjson_mut_val *specific =
        yyjson_mut_obj_add_obj(doc, root, "hookSpecificOutput");
    ok = ok &&
         yyjson_mut_obj_add_str(doc, specific, "hookEventName", event_name);
    yyjson_mut_val *decision =
        yyjson_mut_obj_add_obj(doc, specific, "decision");
    ok = ok && yyjson_mut_obj_add_str(doc, decision, "behavior", "deny") &&
         yyjson_mut_obj_add_str(doc, decision, "message", reason);
  } else if (answer->decision != CCHD_DECISION_STOP ||
             !stop_ends_turn(event_name)) {
    ok = ok && yyjson_mut_obj_add_str(doc, root, "decision", "block") &&
         yyjson_mut_obj_add_str(doc, root, "reason", reason);
  }

  char *json = ok ? yyjson_mut_write(doc, 0, NULL) : NULL;
  yyjson_mut_doc_free(doc);
  return json;
}

static void print_status_json(const cchd_answer_t *answer, int32_t exit_code) {
  const char *status = "allowed";
  if (answer->decision == CCHD_DECISION_ASK) {
    status = "ask_user";
  } else if (exit_code == CCHD_ERROR_BLOCKED) {
    status = "blocked";
  }
  printf("{\"status\":\"%s\",\"exit_code\":%d,\"modified\":%s", status,
         exit_code, answer->modified_data ? "true" : "false");
  if (answer->modified_data) {
    printf(",\"data\":%s", answer->modified_data);
  }
  printf("}\n");
}

int32_t cchd_write_answer(const cchd_answer_t *answer, const char *event_name,
                          const char *input_json_string,
                          const cchd_config_t *config) {
  CHECK_NULL(answer, CCHD_ERROR_BLOCKED);

  const bool hook_json = !cchd_config_is_json_output(config) &&
                         !cchd_config_is_plain_output(config);
  int32_t exit_code = exit_code_for(answer->decision, event_name, hook_json);

  const char *reason = answer->reason;
  switch (answer->decision) {
  case CCHD_DECISION_ALLOW:
    if (reason) {
      fprintf(stderr, "✓ Allowed: %s\n", reason);
    }
    break;
  case CCHD_DECISION_ASK:
    reason = reason ? reason : "The hook server wants you to confirm this";
    fprintf(stderr, "⚠ User approval required: %s\n", reason);
    break;
  case CCHD_DECISION_BLOCK:
    reason = reason ? reason : "Blocked by the hook server";
    fprintf(stderr, "✗ Blocked: %s\n", reason);
    break;
  case CCHD_DECISION_STOP:
    reason = reason ? reason : "Stopped by the hook server";
    fprintf(stderr, "Stopped: %s\n", reason);
    break;
  }

  if (hook_json && answer->decision != CCHD_DECISION_ALLOW) {
    // PermissionRequest is already a question to the user, so "ask" adds nothing.
    if (answer->decision == CCHD_DECISION_ASK &&
        event_is(event_name, "PermissionRequest")) {
      return exit_code;
    }
    char *json = build_hook_json(answer, event_name, reason);
    const bool written =
        json != NULL && printf("%s\n", json) > 0 && fflush(stdout) == 0;
    free(json);
    return written ? exit_code : CCHD_ERROR_BLOCKED;
  }

  if (!answer->suppress_output) {
    if (cchd_config_is_json_output(config)) {
      print_status_json(answer, exit_code);
    } else if (answer->modified_data || input_json_string) {
      printf("%s\n",
             answer->modified_data ? answer->modified_data : input_json_string);
    }
  }
  return exit_code;
}
