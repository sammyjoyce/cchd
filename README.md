# Claude Code Hooks Dispatcher

> [!WARNING]
> **cchd is no longer maintained, and "block" doesn't block in any published version.** Claude Code runs the tool call even when your server answers "block". Don't use cchd as a guard.

[![CI](https://github.com/sammyjoyce/cchd/actions/workflows/ci.yaml/badge.svg)](https://github.com/sammyjoyce/cchd/actions/workflows/ci.yaml)
[![Release](https://img.shields.io/github/v/release/sammyjoyce/cchd)](https://github.com/sammyjoyce/cchd/releases)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)
[![C](https://img.shields.io/badge/C-23-blue.svg)](https://en.wikipedia.org/wiki/C23)
[![Zig Version](https://img.shields.io/badge/Zig-0.15.2-orange.svg)](https://ziglang.org/)

> The fundamental problem of communication is that of reproducing at one point either exactly or approximately a message selected at another point." — Claude Shannon

A lightweight bridge between Claude Code hooks and local or remote servers.

## Why

Claude Hooks Dispatcher (cchd) transforms Claude Code hook events into a common protocol and sends them to your server for a decision. We built this because Claude Code's hook system needs a reliable bridge to custom security policies, and existing solutions were either too complex or too slow for production use.

## Installation

> The quick install gives you v0.2.0, the last release. The rest of this README describes the newer code on `main`, which was never released.

### Quick Install (Recommended)

One-liner that auto-detects your OS and installs the latest release:

```bash
curl -sSL https://raw.githubusercontent.com/sammyjoyce/cchd/main/install | bash
```

This will:

- Download the latest signed release.
- Verify its signature if minisign is installed, and stop if it's wrong.
- Install to `~/.cchd/bin` to avoid requiring sudo privileges.
- Configure your shell PATH for immediate availability.

It doesn't change Claude Code's settings, so cchd isn't active yet. [Run a server](#quick-start-templates) first, then [add cchd to the settings](#claude-settings).

There are builds for Linux on x86-64 and for macOS on Apple silicon. On other platforms, build from source.

### Manual Build from Source

Requirements:

- Zig 0.15.2 from https://ziglang.org/download/ (newer versions don't build cchd).
- libcurl dev headers for HTTP communication.

```bash
git clone https://github.com/sammyjoyce/cchd.git
cd cchd
zig build -Doptimize=ReleaseSafe
sudo cp zig-out/bin/cchd /usr/local/bin/
```

### Verify Installation

Check it's in PATH to ensure the installation succeeded:

```bash
cchd --version
```

Test the dispatcher to verify it can process hook events:

```bash
echo '{"session_id":"test123","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"ls"}}' | cchd
```

Without a running server this prints a connection error and a `deny`, and exits with 2. That is expected: cchd blocks what it can't check.

### Initialize a Template

cchd needs a server that makes the decisions. [Quick Start Templates](#quick-start-templates) shows how to create and start one.

## How It Works

1. Claude emits hook events to stdin.
2. cchd reads the event using bounded buffers (preventing memory exhaustion), parses with yyjson (for speed), and transforms to the CloudEvent schema.
3. Sends the transformed event to your HTTP server with automatic retries and exponential backoff to handle transient failures.
4. Your server answers with status 200 and a decision, such as `{"decision":"allow"}` or `{"decision":"block","reason":"..."}`.
5. cchd passes the decision to Claude Code with its exit code and, where needed, JSON on stdout.

Control flow stays with your server - you can batch decisions, check against policy engines, or integrate with existing security infrastructure.

### What each answer does

| Your server answers | Exit code | What happens to a tool call (`PreToolUse`) |
| :- | :- | :- |
| `"decision": "allow"` or no decision | 0 | Claude Code applies its own permission rules. It can still ask you or refuse. |
| `"decision": "block"`, or `"permissionDecision": "deny"` in `hookSpecificOutput` | 2 | It doesn't run. Claude reads your `reason`. |
| `"permissionDecision": "ask"` in `hookSpecificOutput` | 0 | Claude Code asks you first. With `claude -p` nobody can answer, so it doesn't run. |
| `"continue": false` | 2 | It doesn't run, and Claude ends its turn. |
| `"decision": "modify"` | 0 | **It runs unchanged.** cchd prints `modified_data`, but Claude Code doesn't read it. |
| Nothing usable: no server, another HTTP status, invalid JSON, a decision that is unknown, of the wrong type or there twice, or `permissionDecision` or `behavior` at the top level of the answer | 2 | It doesn't run. With `--fail-open` the exit code is 0 and it runs. |

If an answer contains several decisions, the strictest one counts. A clear block always counts, also next to a mistake or with another HTTP status. cchd doesn't look for a decision in any other field, and it doesn't pass on other fields, such as `additionalContext` or `updatedInput`.

What blocking means depends on the event. After `PostToolUse` the tool has already run, so Claude only reads the reason. On `Stop` and `SubagentStop` it makes Claude keep working. Events such as `Notification` and `SessionStart` can't be blocked. [Claude Code's documentation](https://code.claude.com/docs/en/hooks#exit-code-2-behavior-per-event) has the full list.

Two kinds of events differ:

- `Stop`, `SubagentStop`, `TaskCompleted` and `TeammateIdle`: cchd doesn't block these when it gets no usable answer, because that would keep Claude working until your server is back. It exits with an error code, which Claude Code reports before it goes on.
- `PermissionRequest`: Claude Code ignores exit code 2 here, so cchd exits with 0 and prints a JSON `deny`.

Claude Code also goes on after every exit code except 2, for example when cchd isn't installed, crashes or runs into the hook's timeout. To block then too, add [`"onFailure": "block"`](https://code.claude.com/docs/en/hooks#block-the-action-when-a-hook-fails) next to `"command": "cchd"` in the settings below (Claude Code 2.1.295 or later).

## Configuration

cchd can be configured through multiple methods, listed in order of priority (highest to lowest). This hierarchy allows you to override settings for specific use cases while maintaining global defaults:

1. **Command-line flags** (highest priority)
2. **Environment variables**
3. **Configuration file** (~/.config/cchd/config.json)
4. **Default values**

### Configuration File

Create a configuration file at one of these locations:

- `$CCHD_CONFIG_PATH` (if set)
- `~/.config/cchd/config.json`
- `/etc/cchd/config.json`

Example `config.json` with common settings:

```json
{
  "server_url": "https://my-server.com/hook",
  "timeout_ms": 5000,
  "fail_open": false,
  "debug": false
}
```

### Claude Settings

cchd is active once it is in Claude Code's settings. **Start your server first:** with the settings below, every prompt and tool call goes through cchd, and without a server cchd blocks them.

Add this to `~/.claude/settings.json`. Leave out the events you don't need. If the file already has `"hooks"`, add the events there:

```json
{
  "hooks": {
    "PreToolUse": [
      {
        "matcher": "",
        "hooks": [
          {
            "type": "command",
            "command": "cchd"
          }
        ]
      }
    ],
    "PostToolUse": [
      {
        "matcher": "",
        "hooks": [
          {
            "type": "command",
            "command": "cchd"
          }
        ]
      }
    ],
    "Notification": [
      {
        "hooks": [
          {
            "type": "command",
            "command": "cchd"
          }
        ]
      }
    ],
    "UserPromptSubmit": [
      {
        "hooks": [
          {
            "type": "command",
            "command": "cchd"
          }
        ]
      }
    ],
    "Stop": [
      {
        "hooks": [
          {
            "type": "command",
            "command": "cchd"
          }
        ]
      }
    ],
    "SubagentStop": [
      {
        "hooks": [
          {
            "type": "command",
            "command": "cchd"
          }
        ]
      }
    ],
    "PreCompact": [
      {
        "matcher": "",
        "hooks": [
          {
            "type": "command",
            "command": "cchd"
          }
        ]
      }
    ]
  }
}
```

Per-hook options allow different servers or settings for each event type. This flexibility lets you route security-critical events to one server while sending informational events elsewhere:

```json
{
  "hooks": {
    "PreToolUse": [
      {
        "matcher": "",
        "hooks": [
          {
            "type": "command",
            "command": "cchd"
          }
        ]
      }
    ],
    "PostToolUse": [
      {
        "matcher": "",
        "hooks": [
          {
            "type": "command",
            "command": "cchd --server http://localhost:8081/hook"
          }
        ]
      }
    ]
  }
}
```

### Command-line Options

- `--server URL`: HTTP server endpoint (default: http://localhost:8080/hook). Use HTTPS in production.
- `--timeout MS`: How long one attempt may take, in milliseconds (default: 5000, or `timeout_ms` in the configuration file). cchd tries up to three times, with pauses. Claude Code waits 30 seconds for a `UserPromptSubmit` hook and then lets the prompt through, so stay at 8000 or less there, or add `"onFailure": "block"` to the hook.
- `--fail-open`: Go on when the server gives no usable answer. By default cchd blocks then (fail-closed).
- `--api-key KEY`: Set API key for server authentication.
- `-d, --debug`: Enable debug output to troubleshoot connection issues.
- `-q, --quiet`: Suppress non-essential output for cleaner logs.
- `--json`: Print cchd's own status (`allowed`, `blocked` or `ask_user`) as JSON. For scripts, not for hooks: Claude Code can't read it, so "ask" blocks.
- `--plain`: Print only the event or `modified_data`. Also for scripts, and "ask" blocks here too.
- `--no-color`: Disable colored output (also respects NO_COLOR environment variable).
- `--no-input`: Exit immediately without reading input (useful for testing).
- `--insecure`: Disable SSL certificate verification (use with caution in development only).
- `-h, --help`: Show detailed help with examples.
- `--version`: Show version information for bug reports.

### Environment Variables

- `HOOK_SERVER_URL`: Default server URL (overridden by --server flag). Useful for containerized deployments.
- `HOOK_API_KEY`: API key for authentication.
- `CCHD_CONFIG_PATH`: Path to configuration file when not using default locations.
- `NO_COLOR`: Disable colored output when set. Follows the NO_COLOR standard for accessibility.

## Quick Start Templates

The easiest way to get started is using the `init` command, which creates a working hook server template in your preferred language. These templates include placeholder functions for each hook event type, helping you get started quickly without wrestling with protocol details or boilerplate code.

### Create a Template

Use the init command to create a hook server:

```bash
# One of these
cchd init python
cchd init typescript
cchd init go
```

This will:
- Download the appropriate template for your language
- Save it in `.claude/hooks/` in your current directory
- Display instructions for running the server

### Run Your Server

Run your server in the same directory. It listens on port 8080, where cchd looks for it, and lets everything through until you add your own rules.

#### Python

With [uv](https://docs.astral.sh/uv/), which installs the dependencies by itself:

```bash
uv run .claude/hooks/quickstart-python.py
```

Or without uv:

```bash
python3 -m venv .venv
.venv/bin/pip install aiohttp
.venv/bin/python .claude/hooks/quickstart-python.py
```

#### TypeScript

With [Bun](https://bun.sh):

```bash
bun run .claude/hooks/quickstart-typescript.ts
```

#### Go

```bash
go run .claude/hooks/quickstart-go.go
```

### Check the Connection

In a second terminal:

```bash
echo '{"session_id":"test123","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"ls"}}' | cchd; echo "exit code $?"
```

The exit code must be 0. Then [add cchd to Claude Code's settings](#claude-settings).

### What Templates Provide

- Separate handler functions for each event type (PreToolUse, PostToolUse, etc.) to keep your code organized.
- Type definitions for request/response structures to prevent common errors.
- Basic logging of event data so you can see what Claude is doing.
- Clear comments showing exactly where to add your custom logic—no guesswork required.

## Testing

Run the comprehensive test suite:

```bash
zig build test
```

The test suite covers: build verification, failure modes, template servers, response handling, and exit codes. This exhaustive testing ensures reliability across different configurations and error scenarios.

## Structure

- `src/`: Core implementation.
  - `main.c`: Entry point. `protocol/json.c` reads the server's answer, `io/output.c` turns it into exit code and output.
- `templates/`: Quick start templates for Python, TypeScript, and Go.
- `build.zig`: Build configuration using Zig's build system.
- `test/`: Test suite. `blocking.zig` checks what Claude Code gets for each server answer.
- `install`: Universal install script that works across platforms.

## Requirements

Build requirements: Zig 0.15.2 and libcurl-dev (for HTTP).

Runtime requirements: Only libcurl is needed at runtime. yyjson is statically linked to avoid dependency issues.

## Troubleshooting

- macOS brew missing: Install from https://brew.sh to get required dependencies.
- Linux libcurl missing: Install with `apt install libcurl4-openssl-dev` (Ubuntu/Debian) or equivalent for your distribution.
- Command not found: Add `/usr/local/bin` to your PATH or use the installer which handles this automatically.
- Hooks not triggering: Check Claude Code version supports hooks, verify JSON syntax in settings.json, ensure server is running, and test manually with the echo command above.

## OpenCLI Compliance

This project adheres to the [OpenCLI specification](https://opencli.org/). The CLI interface is documented in `opencli.json`, which can be used by documentation generators, auto-completion tools, and other OpenCLI-compatible utilities. This standardization ensures consistent behavior and enables better tooling integration.

## License

MIT - Copyright (c) 2025 Sam Joyce
