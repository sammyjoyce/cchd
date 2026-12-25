/*
 * Output handling for CCHD.
 * 
 * Tells Claude Code what the server decided. Claude Code reads two things from a
 * command hook: the exit code and one JSON object on stdout. Only exit code 2
 * blocks. Every other code except 0 is an error that Claude Code reports and then
 * ignores. See https://code.claude.com/docs/en/hooks#exit-code-output
 */

#pragma once

#include <stdbool.h>
#include <stdint.h>

#include "../core/types.h"
#include "../protocol/json.h"

// Print the answer in the form Claude Code expects for this event and return the
// exit code for the process. With --json or --plain, stdout keeps its own format,
// so the exit code alone has to carry the decision. event_name may be NULL.
CCHD_NODISCARD int32_t cchd_write_answer(const cchd_answer_t *answer,
                                         const char *event_name,
                                         const char *input_json_string,
                                         const cchd_config_t *config);

// For these events, "block" makes Claude keep working instead of ending its turn.
bool cchd_block_keeps_claude_working(const char *event_name);
