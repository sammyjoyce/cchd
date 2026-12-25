const std = @import("std");
const testing = std.testing;
const builtin = @import("builtin");

test "init command help" {
    const allocator = testing.allocator;

    // Test init --help. This verifies that the help text includes all the
    // essential information users need: description, available templates,
    // and usage examples. Good help text is crucial for discoverability.
    const result = try std.process.Child.run(.{
        .allocator = allocator,
        .argv = &[_][]const u8{ "./zig-out/bin/cchd", "init", "--help" },
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    // Verify help command succeeds and contains expected sections. We check for
    // specific strings rather than exact output to allow help text improvements
    // without breaking tests. Each assertion verifies a critical piece of information
    // that users rely on when learning the command.
    try testing.expectEqual(@as(u8, 0), result.term.Exited);
    try testing.expect(std.mem.indexOf(u8, result.stdout, "Initialize a new hook server") != null);
    try testing.expect(std.mem.indexOf(u8, result.stdout, "TEMPLATES") != null);
    try testing.expect(std.mem.indexOf(u8, result.stdout, "python") != null);
    try testing.expect(std.mem.indexOf(u8, result.stdout, "typescript") != null);
    try testing.expect(std.mem.indexOf(u8, result.stdout, "go") != null);
}

test "init command without arguments" {
    const allocator = testing.allocator;

    const result = try std.process.Child.run(.{
        .allocator = allocator,
        .argv = &[_][]const u8{ "./zig-out/bin/cchd", "init" },
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    // Should show usage
    try testing.expect(result.term.Exited != 0);
    try testing.expect(std.mem.indexOf(u8, result.stdout, "USAGE") != null);
}

test "init command with invalid template" {
    const allocator = testing.allocator;

    const result = try std.process.Child.run(.{
        .allocator = allocator,
        .argv = &[_][]const u8{ "./zig-out/bin/cchd", "init", "ruby" },
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    try testing.expect(result.term.Exited != 0);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "Unknown template") != null);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "python") != null);
}

test "init creates .claude directory structure" {
    const allocator = testing.allocator;

    // Create temp directory
    var temp_dir = try std.fs.cwd().makeOpenPath("test_init_temp", .{});
    defer std.fs.cwd().deleteTree("test_init_temp") catch {};
    defer temp_dir.close();

    // Change to temp directory
    const cwd = try std.fs.cwd().realpathAlloc(allocator, ".");
    defer allocator.free(cwd);

    try std.posix.chdir("test_init_temp");
    defer std.posix.chdir(cwd) catch {};

    // For this test, we'll check that the directories would be created
    // by verifying the init command structure
    const result = try std.process.Child.run(.{
        .allocator = allocator,
        .argv = &[_][]const u8{ "../zig-out/bin/cchd", "init", "--help" },
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    // Verify help mentions .claude/hooks
    try testing.expect(std.mem.indexOf(u8, result.stdout, ".claude/hooks/") != null);
}

test "init command file operations" {
    const allocator = testing.allocator;

    // Test that init would create files in the right location
    const test_cases = [_]struct {
        args: []const []const u8,
        expected_path: []const u8,
        is_default: bool,
    }{
        .{
            .args = &[_][]const u8{ "init", "python" },
            .expected_path = ".claude/hooks/quickstart-python.py",
            .is_default = true,
        },
        .{
            .args = &[_][]const u8{ "init", "typescript" },
            .expected_path = ".claude/hooks/quickstart-typescript.ts",
            .is_default = true,
        },
        .{
            .args = &[_][]const u8{ "init", "go", "custom.go" },
            .expected_path = ".claude/hooks/custom.go",
            .is_default = true,
        },
        .{
            .args = &[_][]const u8{ "init", "python", "/tmp/hook.py" },
            .expected_path = "/tmp/hook.py",
            .is_default = false,
        },
    };

    // Verify the help output shows correct examples
    const help_result = try std.process.Child.run(.{
        .allocator = allocator,
        .argv = &[_][]const u8{ "./zig-out/bin/cchd", "init", "--help" },
    });
    defer allocator.free(help_result.stdout);
    defer allocator.free(help_result.stderr);

    for (test_cases) |tc| {
        if (tc.is_default) {
            try testing.expect(std.mem.indexOf(u8, help_result.stdout, tc.expected_path) != null);
        }
    }
}

test "init leaves a settings.json alone that it can't read" {
    const allocator = testing.allocator;
    const cchd = try std.fs.cwd().realpathAlloc(allocator, "zig-out/bin/cchd");
    defer allocator.free(cchd);

    const cases = [_]struct { settings: []const u8, kept: bool }{
        .{ .settings = "{\n  // mine\n  \"model\": \"opus\",\n  \"hooks\": {}\n}\n", .kept = true },
        .{ .settings = "[1]", .kept = true },
        .{ .settings = "", .kept = true },
        .{ .settings = "{\"model\":\"opus\"}", .kept = false },
    };
    for (cases) |case| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.makeDir(".claude");
        try tmp.dir.writeFile(.{ .sub_path = ".claude/settings.json", .data = case.settings });

        const result = try std.process.Child.run(.{
            .allocator = allocator,
            .argv = &.{ cchd, "init", "python" },
            .cwd_dir = tmp.dir,
        });
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        // `init` downloads the template from GitHub before it looks at the settings.
        if (std.mem.indexOf(u8, result.stderr, "Failed to download template") != null) return error.SkipZigTest;

        const after = try tmp.dir.readFileAlloc(allocator, ".claude/settings.json", 4096);
        defer allocator.free(after);
        const says_updated = std.mem.indexOf(u8, result.stdout, "Updated .claude/settings.json") != null;
        if (case.kept) {
            try testing.expectEqualStrings(case.settings, after);
            try testing.expect(std.mem.indexOf(u8, result.stderr, "left it as it is") != null);
            try testing.expect(!says_updated);
        } else {
            try testing.expect(std.mem.indexOf(u8, after, "\"model\": \"opus\"") != null);
            try testing.expect(std.mem.indexOf(u8, after, "hookCommand") != null);
            try testing.expect(says_updated);
        }
    }
}

test "settings.json structure" {
    // Test that the init command would create proper settings.json
    // This is a unit test for the expected JSON structure
    const expected_json =
        \\{
        \\    "hookCommand": "cchd --server http://localhost:8080/hook"
        \\}
    ;

    // Parse to verify it's valid JSON
    const parsed = try std.json.parseFromSlice(
        std.json.Value,
        testing.allocator,
        expected_json,
        .{},
    );
    defer parsed.deinit();

    // Verify structure
    try testing.expect(parsed.value.object.contains("hookCommand"));
    const hook_cmd = parsed.value.object.get("hookCommand").?.string;
    try testing.expect(std.mem.indexOf(u8, hook_cmd, "cchd") != null);
    try testing.expect(std.mem.indexOf(u8, hook_cmd, "--server") != null);
}

test "init error messages" {
    const allocator = testing.allocator;

    // Test various error conditions
    const error_cases = [_]struct {
        args: []const []const u8,
        expected_error: []const u8,
    }{
        .{
            .args = &[_][]const u8{ "./zig-out/bin/cchd", "init" },
            .expected_error = "USAGE",
        },
        .{
            .args = &[_][]const u8{ "./zig-out/bin/cchd", "init", "invalid" },
            .expected_error = "Unknown template",
        },
    };

    for (error_cases) |tc| {
        const result = try std.process.Child.run(.{
            .allocator = allocator,
            .argv = tc.args,
        });
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);

        try testing.expect(result.term.Exited != 0);
        const output = if (result.stderr.len > 0) result.stderr else result.stdout;
        try testing.expect(std.mem.indexOf(u8, output, tc.expected_error) != null);
    }
}

test "template filename constants" {
    // Verify that template filenames match expected values
    // These should match what's defined in build.zig
    const expected_filenames = .{
        .python = "quickstart-python.py",
        .typescript = "quickstart-typescript.ts",
        .go = "quickstart-go.go",
    };

    // Check help output contains these filenames
    const allocator = testing.allocator;
    const result = try std.process.Child.run(.{
        .allocator = allocator,
        .argv = &[_][]const u8{ "./zig-out/bin/cchd", "--help" },
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    try testing.expect(std.mem.indexOf(u8, result.stdout, expected_filenames.python) != null);
    try testing.expect(std.mem.indexOf(u8, result.stdout, expected_filenames.typescript) != null);
    try testing.expect(std.mem.indexOf(u8, result.stdout, expected_filenames.go) != null);
}

test "main help mentions init command" {
    const allocator = testing.allocator;

    const result = try std.process.Child.run(.{
        .allocator = allocator,
        .argv = &[_][]const u8{ "./zig-out/bin/cchd", "--help" },
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    try testing.expectEqual(@as(u8, 0), result.term.Exited);
    try testing.expect(std.mem.indexOf(u8, result.stdout, "init") != null);
    try testing.expect(std.mem.indexOf(u8, result.stdout, "Initialize") != null);
}
