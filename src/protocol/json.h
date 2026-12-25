/*
 * JSON processing for CCHD.
 * 
 * Central JSON handling using yyjson for performance and correctness.
 * We chose yyjson for its speed, small size, and strict JSON compliance.
 * All JSON operations go through this module to ensure consistent error
 * handling and proper memory management of JSON documents.
 */

#pragma once

#include <stdint.h>
#include <yyjson.h>

#include "../core/error.h"
#include "../core/types.h"

// Forward declaration to access configuration without circular dependency.
// Needed to check output format preferences during JSON processing.
typedef struct cchd_config cchd_config_t;

// Generate RFC3339 timestamp for CloudEvents time field.
// Returns heap-allocated string in format: 2024-03-14T12:34:56.789Z.
// RFC3339 is required by CloudEvents spec and ensures consistent timestamps
// across timezones. Caller must free the returned string.
CCHD_NODISCARD char *cchd_generate_rfc3339_timestamp(void);

// Process input JSON and transform to CloudEvents format for server transmission.
// Validates input JSON, adds CloudEvents envelope, and returns formatted string.
// Returns NULL on error. This transformation enables standardized event processing
// while preserving the original event data in the CloudEvents data field.
CCHD_NODISCARD char *cchd_process_input_to_protocol(
    const char *input_json_string, const cchd_config_t *config);

// What the server wants, ordered by strictness. When one response carries several
// decisions, the strictest one counts.
typedef enum {
  CCHD_DECISION_ALLOW = 0,  // "allow", "approve", "modify", or no decision
  CCHD_DECISION_ASK,        // "ask"
  CCHD_DECISION_BLOCK,      // "block" or "deny"
  CCHD_DECISION_STOP,       // "continue": false
} cchd_decision;

typedef struct {
  cchd_decision decision;
  char *reason;         // From cchd_secure_strdup, NULL when there is none.
  char *modified_data;  // JSON text of modified_data, NULL without "modify".
  bool suppress_output;
} cchd_answer_t;

// Read the server's response into answer, which must be zeroed.
// Returns an error for a response that cchd can't understand. The caller has to
// treat that like a server that didn't answer, never as an "allow".
CCHD_NODISCARD cchd_error cchd_process_server_response(
    const char *response_data, cchd_answer_t *answer);

void cchd_answer_free(cchd_answer_t *answer);

// Get the event name from the hook input, NULL when it can't be read.
// Caller must free the returned string with cchd_secure_free.
CCHD_NODISCARD char *cchd_hook_event_name(const char *input_json_string);
