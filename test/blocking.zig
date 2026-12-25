const std = @import("std");
const testing = std.testing;

// What Claude Code does with a command hook depends on its exit code and on the JSON
// it prints: https://code.claude.com/docs/en/hooks#exit-code-output
// Only exit code 2 blocks. After 1 or any other code the tool call runs anyway, so a
// "block" that exits with 1 is the bug these tests exist for.

const go_on: u8 = 0;
const block: u8 = 2;

const pre_tool_use =
    \\{"session_id":"test123","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"rm -rf /"}}
;

// Port 1 is reserved and has no server.
const no_server = "http://127.0.0.1:1/hook";

fn event(comptime name: []const u8) []const u8 {
    return "{\"session_id\":\"test123\",\"hook_event_name\":\"" ++ name ++ "\"}";
}

/// Hook server on a free port that gives every request the same answer.
const HookServer = struct {
    listener: std.net.Server,
    thread: std.Thread,
    url_buffer: [64]u8,
    url_len: usize,

    fn start(self: *HookServer, status: []const u8, body: []const u8) !void {
        const address = try std.net.Address.parseIp("127.0.0.1", 0);
        self.listener = try address.listen(.{ .reuse_address = true });
        const printed = try std.fmt.bufPrint(&self.url_buffer, "http://127.0.0.1:{d}/hook", .{self.listener.listen_address.getPort()});
        self.url_len = printed.len;
        self.thread = try std.Thread.spawn(.{}, serve, .{ &self.listener, status, body });
    }

    fn url(self: *const HookServer) []const u8 {
        return self.url_buffer[0..self.url_len];
    }

    fn stop(self: *HookServer) void {
        // A connection that sends nothing tells the thread to end.
        if (std.net.tcpConnectToAddress(self.listener.listen_address)) |stream| stream.close() else |_| {}
        self.thread.join();
        self.listener.deinit();
    }

    fn serve(listener: *std.net.Server, status: []const u8, body: []const u8) void {
        while (true) {
            const connection = listener.accept() catch return;
            defer connection.stream.close();
            const got_request = readRequest(connection.stream) catch continue;
            if (!got_request) return;
            var head_buffer: [256]u8 = undefined;
            const head = std.fmt.bufPrint(&head_buffer, "HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ status, body.len }) catch return;
            connection.stream.writeAll(head) catch continue;
            connection.stream.writeAll(body) catch continue;
        }
    }

    // Reads headers and body, so that closing the socket doesn't cut cchd off.
    fn readRequest(stream: std.net.Stream) !bool {
        var buffer: [16 * 1024]u8 = undefined;
        var len: usize = 0;
        while (len < buffer.len) {
            const n = try stream.read(buffer[len..]);
            if (n == 0) return len > 0;
            len += n;
            const head_end = std.mem.indexOf(u8, buffer[0..len], "\r\n\r\n") orelse continue;
            const name = "Content-Length: ";
            const at = std.mem.indexOf(u8, buffer[0..head_end], name) orelse return true;
            const line_end = std.mem.indexOfPos(u8, buffer[0..len], at, "\r\n") orelse return true;
            const body_len = try std.fmt.parseInt(usize, buffer[at + name.len .. line_end], 10);
            if (len >= head_end + 4 + body_len) return true;
        }
        return true;
    }
};

const Run = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,

    fn deinit(self: Run) void {
        testing.allocator.free(self.stdout);
        testing.allocator.free(self.stderr);
    }
};

fn runCchd(input: []const u8, options: []const []const u8, env: ?*const std.process.EnvMap) !Run {
    const allocator = testing.allocator;
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, &.{ "./zig-out/bin/cchd", "--no-color" });
    try argv.appendSlice(allocator, options);

    var child = std.process.Child.init(argv.items, allocator);
    child.stdin_behavior = .Pipe;
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Pipe;
    child.env_map = env;
    try child.spawn();
    // cchd stops reading when the input is too large.
    child.stdin.?.writeAll(input) catch |err| if (err != error.BrokenPipe) return err;
    child.stdin.?.close();
    child.stdin = null;

    var stdout: std.ArrayList(u8) = .empty;
    errdefer stdout.deinit(allocator);
    var stderr: std.ArrayList(u8) = .empty;
    errdefer stderr.deinit(allocator);
    try child.collectOutput(allocator, &stdout, &stderr, 4 * 1024 * 1024);
    const term = try child.wait();
    return .{
        // A crash is no decision either: Claude Code goes on after it.
        .code = if (term == .Exited) term.Exited else 255,
        .stdout = try stdout.toOwnedSlice(allocator),
        .stderr = try stderr.toOwnedSlice(allocator),
    };
}

/// Runs cchd against a server that answers `status` and `body`.
fn ask(status: []const u8, body: []const u8, input: []const u8, options: []const []const u8) !Run {
    const allocator = testing.allocator;
    var server: HookServer = undefined;
    try server.start(status, body);
    defer server.stop();

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, &.{ "--server", server.url() });
    try argv.appendSlice(allocator, options);
    return runCchd(input, argv.items, null);
}

fn expectCode(expected: u8, run: Run, what: []const u8) !void {
    if (run.code == expected) return;
    std.debug.print("\n{s}: exit code {d}, expected {d}\nstdout: {s}\nstderr: {s}\n", .{ what, run.code, expected, run.stdout, run.stderr });
    return error.WrongExitCode;
}

/// Follows `path` through the JSON object on stdout and compares the string there.
fn expectJson(run: Run, path: []const []const u8, expected: []const u8) !void {
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, run.stdout, .{});
    defer parsed.deinit();
    var value = parsed.value;
    for (path) |key| {
        value = value.object.get(key) orelse {
            std.debug.print("\nno \"{s}\" in {s}\n", .{ key, run.stdout });
            return error.MissingField;
        };
    }
    try testing.expectEqualStrings(expected, value.string);
}

test "a server that says no blocks the tool call" {
    const answers = [_][]const u8{
        \\{"decision":"block","reason":"not here"}
        ,
        \\{"decision":"block"}
        ,
        \\{"decision":"block","reason":"not here","suppressOutput":true}
        ,
        \\{"decision":"deny","reason":"not here"}
        ,
        \\{"continue":false,"stopReason":"not here"}
        ,
        \\{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"not here"}}
        ,
        \\{"hookSpecificOutput":{"permissionDecision":"deny"}}
        ,
        // The strictest decision counts.
        \\{"decision":"block","hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow"}}
        ,
        \\{"decision":"allow","hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny"}}
        ,
    };
    for (answers) |answer| {
        for ([_][]const []const u8{ &.{}, &.{"--fail-open"}, &.{"--quiet"}, &.{"--json"}, &.{"--plain"} }) |options| {
            const run = try ask("200 OK", answer, pre_tool_use, options);
            defer run.deinit();
            try expectCode(block, run, answer);
        }
    }
}

test "the block reason reaches Claude Code" {
    const run = try ask("200 OK",
        \\{"decision":"block","reason":"no \"rm\" here"}
    , pre_tool_use, &.{});
    defer run.deinit();
    try expectCode(block, run, "block");
    try testing.expect(std.mem.indexOf(u8, run.stderr, "no \"rm\" here") != null);
    try expectJson(run, &.{ "hookSpecificOutput", "hookEventName" }, "PreToolUse");
    try expectJson(run, &.{ "hookSpecificOutput", "permissionDecision" }, "deny");
    try expectJson(run, &.{ "hookSpecificOutput", "permissionDecisionReason" }, "no \"rm\" here");
}

test "block works on other events" {
    const answer =
        \\{"decision":"block","reason":"No such file"}
    ;
    // With an empty stdout, Claude Code takes "No such file" on Stop for a missing hook script.
    inline for (.{ "UserPromptSubmit", "Stop", "SubagentStop", "PostToolUse", "PreCompact" }) |name| {
        const run = try ask("200 OK", answer, event(name), &.{});
        defer run.deinit();
        try expectCode(block, run, name);
        try expectJson(run, &.{"decision"}, "block");
        try expectJson(run, &.{"reason"}, "No such file");
    }
}

test "PermissionRequest is denied with JSON, because Claude Code ignores exit code 2 there" {
    const answers = [_][]const u8{
        \\{"decision":"block","reason":"not here"}
        ,
        \\{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny","message":"not here"}}}
        ,
    };
    for (answers) |answer| {
        const run = try ask("200 OK", answer, event("PermissionRequest"), &.{});
        defer run.deinit();
        try expectCode(go_on, run, answer);
        try expectJson(run, &.{ "hookSpecificOutput", "decision", "behavior" }, "deny");
        try expectJson(run, &.{ "hookSpecificOutput", "decision", "message" }, "not here");
    }
    const run = try runCchd(event("PermissionRequest"), &.{ "--server", no_server }, null);
    defer run.deinit();
    try expectJson(run, &.{ "hookSpecificOutput", "decision", "behavior" }, "deny");
}

test "ask makes Claude Code ask instead of blocking" {
    const answer =
        \\{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"ask","permissionDecisionReason":"sure?"},"suppressOutput":true}
    ;
    {
        const run = try ask("200 OK", answer, pre_tool_use, &.{});
        defer run.deinit();
        try expectCode(go_on, run, "ask");
        try expectJson(run, &.{ "hookSpecificOutput", "permissionDecision" }, "ask");
        try expectJson(run, &.{ "hookSpecificOutput", "permissionDecisionReason" }, "sure?");
    }
    // Nothing on stdout can ask here, so exit code 0 would allow the call.
    for ([_][]const u8{ "--json", "--plain" }) |option| {
        const run = try ask("200 OK", answer, pre_tool_use, &.{option});
        defer run.deinit();
        try expectCode(block, run, option);
    }
    {
        const run = try ask("200 OK", answer, event("UserPromptSubmit"), &.{});
        defer run.deinit();
        try expectCode(block, run, "ask on an event that can't ask");
    }
}

test "continue false stops the turn" {
    const answer =
        \\{"continue":false,"stopReason":"enough"}
    ;
    {
        const run = try ask("200 OK", answer, pre_tool_use, &.{});
        defer run.deinit();
        try expectJson(run, &.{"stopReason"}, "enough");
        try expectJson(run, &.{ "hookSpecificOutput", "permissionDecision" }, "deny");
    }
    // Exit code 2 on Stop means "keep working", which is the opposite.
    const run = try ask("200 OK", answer, event("Stop"), &.{});
    defer run.deinit();
    try expectCode(go_on, run, "continue false on Stop");
    try expectJson(run, &.{"stopReason"}, "enough");
}

test "allow, modify and no decision go on" {
    const answers = [_][]const u8{
        \\{"decision":"allow"}
        ,
        \\{"decision":"approve"}
        ,
        \\{"decision":""}
        ,
        \\{"decision":null}
        ,
        \\{"version":"1.0"}
        ,
        \\{}
        ,
        \\{"continue":true}
        ,
        \\{"continue":null,"permissionDecision":null,"hookSpecificOutput":null}
        ,
        \\{"hookSpecificOutput":{"hookEventName":"PreToolUse","decision":null}}
        ,
        \\{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow"}}
        ,
    };
    for (answers) |answer| {
        const run = try ask("200 OK", answer, pre_tool_use, &.{});
        defer run.deinit();
        try expectCode(go_on, run, answer);
        // cchd must not turn "allow" into a skipped permission prompt.
        try testing.expect(std.mem.indexOf(u8, run.stdout, "permissionDecision") == null);
        try expectJson(run, &.{"session_id"}, "test123");
    }
    const run = try ask("200 OK",
        \\{"decision":"modify","modified_data":{"tool_name":"Read"}}
    , pre_tool_use, &.{});
    defer run.deinit();
    try expectCode(go_on, run, "modify");
    try expectJson(run, &.{"tool_name"}, "Read");
}

test "without a usable answer cchd blocks, and goes on with --fail-open" {
    const answers = [_][2][]const u8{
        .{ "200 OK", "" },
        .{ "200 OK", "<html>login</html>" },
        .{ "200 OK", "[]" },
        .{ "200 OK", "{\"decision\":\"dney\"}" },
        .{ "200 OK", "{\"decision\":false}" },
        .{ "204 No Content", "" },
        .{ "302 Found", "" },
        .{ "401 Unauthorized", "{\"decision\":\"allow\"}" },
        .{ "404 Not Found", "{}" },
        .{ "500 Internal Server Error", "{}" },
    };
    for (answers) |answer| {
        const closed = try ask(answer[0], answer[1], pre_tool_use, &.{});
        defer closed.deinit();
        try expectCode(block, closed, answer[0]);
        try expectJson(closed, &.{ "hookSpecificOutput", "permissionDecision" }, "deny");

        const open = try ask(answer[0], answer[1], pre_tool_use, &.{"--fail-open"});
        defer open.deinit();
        try expectCode(go_on, open, answer[0]);
    }
    for ([_][]const []const u8{ &.{}, &.{"--quiet"}, &.{"--json"}, &.{"--plain"} }) |options| {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(testing.allocator);
        try argv.appendSlice(testing.allocator, &.{ "--server", no_server });
        try argv.appendSlice(testing.allocator, options);
        const run = try runCchd(pre_tool_use, argv.items, null);
        defer run.deinit();
        try expectCode(block, run, "no server");
    }
    const open = try runCchd(pre_tool_use, &.{ "--server", no_server, "--fail-open" }, null);
    defer open.deinit();
    try expectCode(go_on, open, "no server, --fail-open");
}

test "a decision in the wrong place or form is no usable answer" {
    const answers = [_][]const u8{
        \\{"hookSpecificOutput":{"decision":"deny"}}
        ,
        \\{"hookSpecificOutput":{"decision":["deny"]}}
        ,
        \\{"hookSpecificOutput":"deny"}
        ,
        \\{"hookSpecificOutput":[{"permissionDecision":"deny"}]}
        ,
        \\{"permissionDecision":"deny","permissionDecisionReason":"not here"}
        ,
        \\{"behavior":"deny","message":"not here"}
        ,
        \\{"hookSpecificOutput":{"behavior":"deny","message":"not here"}}
        ,
        \\{"decision":"allow","permissionDecision":"deny"}
        ,
        \\{"continue":"false"}
        ,
        \\{"continue":0}
        ,
        \\{"decision":"allow","decision":"allow"}
        ,
        \\{"continue":true,"continue":true}
        ,
    };
    for (answers) |answer| {
        const closed = try ask("200 OK", answer, pre_tool_use, &.{});
        defer closed.deinit();
        try expectCode(block, closed, answer);

        const open = try ask("200 OK", answer, pre_tool_use, &.{"--fail-open"});
        defer open.deinit();
        try expectCode(go_on, open, answer);
    }
}

test "a clear block counts next to a mistake, also with --fail-open" {
    const answers = [_][]const u8{
        \\{"decision":"allow","decision":"block"}
        ,
        \\{"decision":"block","decision":"allow"}
        ,
        \\{"continue":false,"continue":true}
        ,
        \\{"hookSpecificOutput":{"permissionDecision":"allow","permissionDecision":"deny"}}
        ,
        \\{"hookSpecificOutput":{"permissionDecision":"allow"},"hookSpecificOutput":{"permissionDecision":"deny"}}
        ,
        \\{"hookSpecificOutput":{"decision":{"behavior":"allow"},"decision":{"behavior":"deny"}}}
        ,
        \\{"decision":"block","continue":"true"}
        ,
        \\{"decision":"block","hookSpecificOutput":"none"}
        ,
    };
    for (answers) |answer| {
        for ([_][]const []const u8{ &.{}, &.{"--fail-open"} }) |options| {
            const run = try ask("200 OK", answer, pre_tool_use, options);
            defer run.deinit();
            try expectCode(block, run, answer);
        }
    }
}

test "a block with another status than 200 counts, also when the next server allows" {
    const allocator = testing.allocator;
    const answer =
        \\{"decision":"block","reason":"not here"}
    ;
    for ([_][]const u8{ "403 Forbidden", "500 Internal Server Error" }) |status| {
        var first: HookServer = undefined;
        try first.start(status, answer);
        defer first.stop();
        var second: HookServer = undefined;
        try second.start("200 OK", "{\"decision\":\"allow\"}");
        defer second.stop();

        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const config = try std.fmt.allocPrint(allocator, "{{\"server_urls\":[\"{s}\",\"{s}\"]}}", .{ first.url(), second.url() });
        defer allocator.free(config);
        try tmp.dir.writeFile(.{ .sub_path = "config.json", .data = config });
        const path = try tmp.dir.realpathAlloc(allocator, "config.json");
        defer allocator.free(path);
        var env = try std.process.getEnvMap(allocator);
        defer env.deinit();
        try env.put("CCHD_CONFIG_PATH", path);

        for ([_][]const []const u8{ &.{}, &.{"--fail-open"} }) |options| {
            const run = try runCchd(pre_tool_use, options, &env);
            defer run.deinit();
            try expectCode(block, run, status);
            try expectJson(run, &.{ "hookSpecificOutput", "permissionDecisionReason" }, "not here");
        }
    }
}

test "a dead server doesn't keep Claude working" {
    // Exit code 2 would do that on these events. Any other code but 0 shows the error.
    inline for (.{ "Stop", "SubagentStop", "TaskCompleted", "TeammateIdle" }) |name| {
        const run = try runCchd(event(name), &.{ "--server", no_server }, null);
        defer run.deinit();
        try testing.expect(run.code != block and run.code != go_on);
        try testing.expectEqualStrings("", run.stdout);
    }
    const bad_option = try runCchd(event("Stop"), &.{"--no-such-option"}, null);
    defer bad_option.deinit();
    try testing.expect(bad_option.code != block and bad_option.code != go_on);
}

test "bad input and bad configuration block too" {
    const allocator = testing.allocator;
    {
        // Larger than cchd reads. It used to let such a call through unchecked.
        const content = try allocator.alloc(u8, 600 * 1024);
        defer allocator.free(content);
        @memset(content, 'a');
        const input = try std.fmt.allocPrint(allocator, "{{\"session_id\":\"t\",\"hook_event_name\":\"PreToolUse\",\"tool_name\":\"Write\",\"tool_input\":{{\"content\":\"{s}\"}}}}", .{content});
        defer allocator.free(input);
        const run = try runCchd(input, &.{ "--server", no_server }, null);
        defer run.deinit();
        try expectCode(block, run, "input too large");
    }
    for ([_][]const u8{ "", "not valid json", "[]", "{}", "{\"hook_event_name\":\"PreToolUse\"}" }) |input| {
        const closed = try runCchd(input, &.{ "--server", no_server }, null);
        defer closed.deinit();
        try expectCode(block, closed, input);

        // Still an error with --fail-open, but one that Claude Code goes on after.
        const open = try runCchd(input, &.{ "--server", no_server, "--fail-open" }, null);
        defer open.deinit();
        try testing.expect(open.code != block and open.code != go_on);
    }
    for ([_][]const []const u8{ &.{"--fail-closed"}, &.{"-v"}, &.{ "--server", "ftp://127.0.0.1/hook" } }) |options| {
        const run = try runCchd(pre_tool_use, options, null);
        defer run.deinit();
        try expectCode(block, run, options[0]);
    }
    {
        // server_urls without a usable entry made cchd free the same memory twice.
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(.{ .sub_path = "config.json", .data = "{\"server_urls\":[1,2]}" });
        const path = try tmp.dir.realpathAlloc(allocator, "config.json");
        defer allocator.free(path);
        var env = try std.process.getEnvMap(allocator);
        defer env.deinit();
        try env.put("CCHD_CONFIG_PATH", path);
        const run = try runCchd(pre_tool_use, &.{ "--server", no_server }, &env);
        defer run.deinit();
        try expectCode(block, run, "server_urls without a string");
    }
}

test "--json names the decision" {
    const cases = [_]struct { answer: []const u8, status: []const u8 }{
        .{ .answer = "{\"decision\":\"allow\"}", .status = "allowed" },
        .{ .answer = "{\"decision\":\"block\"}", .status = "blocked" },
        .{ .answer = "{\"decision\":\"dney\"}", .status = "blocked" },
        .{ .answer = "{\"hookSpecificOutput\":{\"permissionDecision\":\"ask\"}}", .status = "ask_user" },
    };
    for (cases) |case| {
        const run = try ask("200 OK", case.answer, pre_tool_use, &.{"--json"});
        defer run.deinit();
        try expectJson(run, &.{"status"}, case.status);
    }
}
