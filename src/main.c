/*
 * Claude Code Hooks Dispatcher (cchd) - Main entry point.
 *
 * This dispatcher bridges Claude Code hooks with HTTP servers for custom event
 * handling. It receives hook events from Claude Code on stdin, forwards them
 * to a configured HTTP server, and returns the server's response.
 */

#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <yyjson.h>

#include "cli/args.h"
#include "cli/help.h"
#include "core/config.h"
#include "core/error.h"
#include "core/types.h"
#include "io/input.h"
#include "io/output.h"
#include "network/http.h"
#include "protocol/json.h"
#include "protocol/validation.h"
#include "utils/colors.h"
#include "utils/logging.h"
#include "utils/memory.h"

#if __STDC_VERSION__ >= 201112L
static _Thread_local int thread_id = 0;
#endif

// On an error the caller still owns *config, so it can look up fail_open.
static cchd_error initialize_cchd(int argc, char *argv[],
                                  cchd_config_t **config) {
  // Show help if no input and no arguments
  if (isatty(STDIN_FILENO) && argc == 1) {
    cchd_print_concise_help(argv[0]);
    exit(0);
  }

  // Create configuration
  cchd_error err = cchd_config_create(config);
  if (err != CCHD_SUCCESS) {
    return err;
  }

  // Load configuration from various sources
  (void)cchd_config_load_file(*config, NULL);  // Load from default locations
  (void)cchd_config_load_env(*config);

  // Parse command line arguments (may exit for --help or --version)
  err = cchd_parse_args(argc, argv, *config);
  if (err != CCHD_SUCCESS) {
    return err;
  }

  // Validate server URLs
  bool has_valid_server = false;
  for (size_t i = 0; i < cchd_config_get_server_count(*config); i++) {
    const char *url = cchd_config_get_server_url(*config, i);
    if (cchd_validate_server_url(url, *config)) {
      has_valid_server = true;
    }
  }

  if (!has_valid_server) {
    if (!cchd_config_is_quiet(*config) &&
        !cchd_config_is_json_output(*config)) {
      fprintf(stderr, "Error: No valid server URLs configured\n");
      fprintf(stderr, "Use --server to specify a server URL\n");
    }
    return CCHD_ERROR_INVALID_URL;
  }

  // Set up debug logging if requested
  if (cchd_config_is_debug(*config)) {
    cchd_log_set_level(LOG_LEVEL_DEBUG);
    LOG_DEBUG("Debug mode enabled");
    LOG_DEBUG("Configuration:");
    for (size_t i = 0; i < cchd_config_get_server_count(*config); i++) {
      LOG_DEBUG("  server_url[%zu]: %s", i,
                cchd_config_get_server_url(*config, i));
    }
    LOG_DEBUG("  timeout_ms: %lld",
              (long long)cchd_config_get_timeout_ms(*config));
    LOG_DEBUG("  fail_open: %s",
              cchd_config_is_fail_open(*config) ? "true" : "false");
  }

  // Initialize HTTP subsystem
  err = cchd_http_init();
  if (err != CCHD_SUCCESS) {
    return err;
  }

  // Check if stdin is a terminal (no piped input)
  if (isatty(STDIN_FILENO)) {
    cchd_print_concise_help(argv[0]);
    cchd_http_cleanup();
    cchd_config_destroy(*config);
    exit(0);
  }

  if (cchd_config_is_no_input(*config)) {
    if (!cchd_config_is_quiet(*config)) {
      fprintf(stderr, "No input mode - exiting\n");
    }
    exit(0);
  }

  return CCHD_SUCCESS;
}

static cchd_error check_input(const char *input, const cchd_config_t *config) {
  const bool silent =
      cchd_config_is_quiet(config) || cchd_config_is_json_output(config);
  if (input == NULL) {
    if (!silent) {
      const char *red = cchd_use_colors(config) ? COLOR_RED : "";
      const char *reset = cchd_use_colors(config) ? COLOR_RESET : "";
      fprintf(stderr, "%sError reading input from stdin%s\n", red, reset);
    }
    return CCHD_ERROR_IO;
  }
  if (strlen(input) == 0) {
    if (!silent) {
      fprintf(stderr, "Error: Empty input\n");
      fprintf(stderr, "Expected JSON hook event on stdin\n");
    }
    return CCHD_ERROR_INVALID_JSON;
  }
  return CCHD_SUCCESS;
}

static cchd_error transform_input_json(const char *input_json_string,
                                       const cchd_config_t *config,
                                       char **protocol_json) {
  *protocol_json = cchd_process_input_to_protocol(input_json_string, config);
  if (*protocol_json != NULL) {
    return CCHD_SUCCESS;
  }
  // The error has already been reported by cchd_process_input_to_protocol.
  // Valid JSON means that the hook fields were wrong.
  yyjson_doc *test_doc =
      yyjson_read(input_json_string, strlen(input_json_string), 0);
  const cchd_error err =
      test_doc != NULL ? CCHD_ERROR_INVALID_HOOK : CCHD_ERROR_INVALID_JSON;
  yyjson_doc_free(test_doc);
  return err;
}

static cchd_error ask_server(const cchd_config_t *config,
                             const char *protocol_json_string,
                             const char *program_name, cchd_answer_t *answer) {
  cchd_response_buffer_t response = {.data = NULL, .size = 0, .capacity = 0};
  const int32_t http_status = cchd_send_request_to_server(
      config, protocol_json_string, &response, program_name);

  cchd_error err = CCHD_ERROR_ALL_SERVERS_FAILED;
  if (http_status == 200 && response.data != NULL) {
    err = cchd_process_server_response(response.data, answer);
  }
  if (response.data != NULL) {
    cchd_secure_free(response.data, response.capacity);
  }

  if (err != CCHD_SUCCESS && !cchd_config_is_fail_open(config) &&
      !cchd_config_is_quiet(config)) {
    fprintf(stderr, "Error: No usable answer from the hook server:\n");
    for (size_t i = 0; i < cchd_config_get_server_count(config); i++) {
      fprintf(stderr, "  • %s\n", cchd_config_get_server_url(config, i));
    }
    fprintf(stderr, "To allow operations when that happens:\n");
    fprintf(stderr, "  • Add the --fail-open flag\n");
    fprintf(stderr, "  • Or fix the server connection\n");
  }
  return err;
}

// cchd could not get a decision. Without --fail-open that blocks, whatever went
// wrong: exiting with the error code itself would let Claude Code go on.
static int32_t write_failure(cchd_error err, bool server_failed,
                             const char *event_name,
                             const char *input_json_string,
                             const cchd_config_t *config) {
  cchd_answer_t answer = {0};

  if (cchd_config_is_fail_open(config)) {
    return server_failed ? cchd_write_answer(&answer, event_name,
                                             input_json_string, config)
                         : (int32_t)err;
  }
  // Blocking these would keep Claude working until the server is back. Claude
  // Code's own "onFailure": "block" leaves them out for the same reason.
  if (cchd_block_keeps_claude_working(event_name)) {
    return err;
  }

  char reason[256];
  snprintf(reason, sizeof(reason),
           "cchd could not check this with the hook server: %s",
           cchd_strerror(err));
  answer.decision = CCHD_DECISION_BLOCK;
  answer.reason = reason;
  return cchd_write_answer(&answer, event_name, input_json_string, config);
}

int main(int argc, char *argv[]) {
#if __STDC_VERSION__ >= 201112L
  (void)thread_id;  // Suppress unused variable warning
#endif

  // Start performance timing
  struct timespec start_time, end_time;
  clock_gettime(CLOCK_MONOTONIC, &start_time);

  // Initialize logging
  cchd_log_init();

  // Initialize configuration
  cchd_config_t *config = NULL;
  cchd_error err = initialize_cchd(argc, argv, &config);
  if (err != CCHD_SUCCESS && isatty(STDIN_FILENO)) {
    cchd_config_destroy(config);
    return CCHD_ERROR_BLOCKED;
  }

  // Read the event even after a configuration error, because what a failure has
  // to do depends on the event.
  char *input_json_string = cchd_read_input_from_stdin();
  char *event_name = cchd_hook_event_name(input_json_string);
  if (err == CCHD_SUCCESS) {
    err = check_input(input_json_string, config);
  }

  char *protocol_json_string = NULL;
  if (err == CCHD_SUCCESS) {
    err =
        transform_input_json(input_json_string, config, &protocol_json_string);
  }

  int32_t program_exit_code;
  if (err != CCHD_SUCCESS) {
    program_exit_code =
        write_failure(err, false, event_name, input_json_string, config);
  } else {
    cchd_answer_t answer = {0};
    err = ask_server(config, protocol_json_string, argv[0], &answer);
    program_exit_code =
        err == CCHD_SUCCESS
            ? cchd_write_answer(&answer, event_name, input_json_string, config)
            : write_failure(err, true, event_name, input_json_string, config);
    cchd_answer_free(&answer);
  }

  // Cleanup resources
  if (protocol_json_string != NULL) {
    cchd_secure_free(protocol_json_string, strlen(protocol_json_string) + 1);
  }
  if (event_name != NULL) {
    cchd_secure_free(event_name, strlen(event_name) + 1);
  }
  if (input_json_string != NULL) {
    cchd_secure_free(input_json_string, strlen(input_json_string) + 1);
  }
  cchd_http_cleanup();
  cchd_config_destroy(config);

  // Calculate total processing time
  clock_gettime(CLOCK_MONOTONIC, &end_time);
  int64_t elapsed_ms = (end_time.tv_sec - start_time.tv_sec) * 1000 +
                       (end_time.tv_nsec - start_time.tv_nsec) / 1000000;
  LOG_INFO("Request processed in %ld ms with exit code %d", (long)elapsed_ms,
           program_exit_code);

  return program_exit_code;
}
