const std = @import("std");
const testing = std.testing;

// cchd blocks while no server runs. If `install` switched it on, Claude Code would stop at
// the first prompt of somebody who only installed cchd.

/// A home folder in which `install` runs with local files instead of downloads.
const Home = struct {
    tmp: std.testing.TmpDir,
    path: []const u8,

    fn init(allocator: std.mem.Allocator) !Home {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.makeDir("bin");
        try tmp.dir.makeDir("home");
        try writeScript(tmp.dir, "bin/curl",
            \\#!/usr/bin/env bash
            \\while [ $# -gt 0 ]; do [ "$1" = -o ] && out=$2; shift; done
            \\cp "$TEST_ARCHIVE" "$out"
            \\
        );
        // The archive isn't signed. This test is about the settings.
        try writeScript(tmp.dir, "bin/minisign", "#!/usr/bin/env bash\n");
        return .{ .tmp = tmp, .path = try tmp.dir.realpathAlloc(allocator, ".") };
    }

    fn deinit(self: *Home, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        self.tmp.cleanup();
    }

    fn writeScript(dir: std.fs.Dir, name: []const u8, content: []const u8) !void {
        const file = try dir.createFile(name, .{ .mode = 0o755 });
        defer file.close();
        try file.writeAll(content);
    }

    /// Runs `install` with the built cchd, checks that it got to its end, and returns what it printed.
    fn install(self: *Home, allocator: std.mem.Allocator) ![]const u8 {
        const result = try self.run(allocator, "zig-out/bin", "bin");
        defer allocator.free(result.stderr);
        errdefer allocator.free(result.stdout);
        errdefer std.debug.print("install printed:\n{s}{s}\n", .{ result.stdout, result.stderr });
        try testing.expectEqual(std.process.Child.Term{ .Exited = 0 }, result.term);
        try testing.expect(std.mem.indexOf(u8, result.stdout, "Installation complete!") != null);
        try self.tmp.dir.access("home/.cchd/bin/cchd", .{});
        return result.stdout;
    }

    /// Runs `install` with the cchd in `source`, and with `first_in_path` before the other folders.
    fn run(self: *Home, allocator: std.mem.Allocator, source: []const u8, first_in_path: []const u8) !std.process.Child.RunResult {
        const archive = try std.fs.path.join(allocator, &.{ self.path, "cchd.tar.gz" });
        defer allocator.free(archive);
        const tar = try std.process.Child.run(.{
            .allocator = allocator,
            .argv = &.{ "tar", "-czf", archive, "-C", source, "cchd" },
        });
        allocator.free(tar.stdout);
        allocator.free(tar.stderr);
        try testing.expectEqual(std.process.Child.Term{ .Exited = 0 }, tar.term);

        const script = try std.fs.cwd().realpathAlloc(allocator, "install");
        defer allocator.free(script);
        const home = try std.fs.path.join(allocator, &.{ self.path, "home" });
        defer allocator.free(home);

        var env = try std.process.getEnvMap(allocator);
        defer env.deinit();
        const path = try std.fmt.allocPrint(allocator, "{s}/{s}:{s}/bin:{s}", .{ self.path, first_in_path, self.path, env.get("PATH").? });
        defer allocator.free(path);
        // On GitHub, `install` would add its folder to the PATH of the next steps.
        env.remove("GITHUB_ACTIONS");
        env.remove("XDG_CONFIG_HOME");
        try env.put("PATH", path);
        try env.put("HOME", home);
        try env.put("SHELL", "/bin/bash");
        try env.put("NO_COLOR", "1");
        // Not the version of a cchd that this machine may have.
        try env.put("VERSION", "9.9.9");
        try env.put("TEST_ARCHIVE", archive);

        return std.process.Child.run(.{
            .allocator = allocator,
            .argv = &.{ "bash", script },
            .cwd = self.path,
            .env_map = &env,
        });
    }
};

test "install doesn't create settings in an empty home folder" {
    const allocator = testing.allocator;
    var home = try Home.init(allocator);
    defer home.deinit(allocator);

    const output = try home.install(allocator);
    defer allocator.free(output);

    try testing.expectError(error.FileNotFound, home.tmp.dir.access("home/.claude", .{}));
    try testing.expect(std.mem.indexOf(u8, output, "cchd isn't active yet") != null);
    try testing.expect(std.mem.indexOf(u8, output, "https://github.com/sammyjoyce/cchd#claude-settings") != null);
}

test "install doesn't create settings when it finds a shell config" {
    const allocator = testing.allocator;
    var home = try Home.init(allocator);
    defer home.deinit(allocator);
    try home.tmp.dir.writeFile(.{ .sub_path = "home/.bashrc", .data = "" });

    const output = try home.install(allocator);
    defer allocator.free(output);

    try testing.expectError(error.FileNotFound, home.tmp.dir.access("home/.claude", .{}));
    try testing.expect(std.mem.indexOf(u8, output, "cchd isn't active yet") != null);
}

test "install leaves existing settings byte for byte the same" {
    const allocator = testing.allocator;
    const cases = [_]struct { settings: []const u8, message: []const u8 }{
        .{ .settings = "{ \"model\":\"opus\",\r\n\t\"note\": \"\u{e9}\" }  ", .message = "cchd isn't active yet" },
        .{ .settings = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"cchd\"}]}]}}", .message = "already uses cchd" },
        .{ .settings = "", .message = "cchd isn't active yet" },
    };
    for (cases) |case| {
        var home = try Home.init(allocator);
        defer home.deinit(allocator);
        try home.tmp.dir.writeFile(.{ .sub_path = "home/.bashrc", .data = "" });
        try home.tmp.dir.makeDir("home/.claude");
        try home.tmp.dir.writeFile(.{ .sub_path = "home/.claude/settings.json", .data = case.settings });

        const output = try home.install(allocator);
        defer allocator.free(output);

        const after = try home.tmp.dir.readFileAlloc(allocator, "home/.claude/settings.json", 4096);
        defer allocator.free(after);
        try testing.expectEqualStrings(case.settings, after);
        try testing.expect(std.mem.indexOf(u8, output, case.message) != null);
    }
}

test "install stops when the installed cchd can't start" {
    const allocator = testing.allocator;
    var home = try Home.init(allocator);
    defer home.deinit(allocator);
    try home.tmp.dir.writeFile(.{ .sub_path = "home/.bashrc", .data = "" });
    // What a Linux without libcurl does. Claude Code goes on after exit code 127.
    try home.tmp.dir.makeDir("broken");
    try Home.writeScript(home.tmp.dir, "broken/cchd", "#!/bin/sh\necho 'libcurl.so.4: cannot open shared object file' >&2\nexit 127\n");
    const broken = try std.fs.path.join(allocator, &.{ home.path, "broken" });
    defer allocator.free(broken);

    const result = try home.run(allocator, broken, "bin");
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    try testing.expectEqual(std.process.Child.Term{ .Exited = 1 }, result.term);
    try testing.expect(std.mem.indexOf(u8, result.stdout, "Installation complete!") == null);
    try testing.expect(std.mem.indexOf(u8, result.stdout, "libcurl.so.4: cannot open") != null);
}

test "install warns when another cchd comes first in PATH" {
    const allocator = testing.allocator;
    var home = try Home.init(allocator);
    defer home.deinit(allocator);
    try home.tmp.dir.writeFile(.{ .sub_path = "home/.bashrc", .data = "" });
    try home.tmp.dir.makeDir("old");
    try Home.writeScript(home.tmp.dir, "old/cchd", "#!/bin/sh\necho 'cchd 0.2.0'\n");

    for ([_][]const u8{ "old", "home/.cchd/bin:/unused" }, [_]bool{ true, false }) |first_in_path, warns| {
        const result = try home.run(allocator, "zig-out/bin", first_in_path);
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        errdefer std.debug.print("install printed:\n{s}{s}\n", .{ result.stdout, result.stderr });
        try testing.expectEqual(std.process.Child.Term{ .Exited = 0 }, result.term);
        const warned = std.mem.indexOf(u8, result.stdout, "old/cchd comes first in your PATH") != null;
        try testing.expectEqual(warns, warned);
    }
}
