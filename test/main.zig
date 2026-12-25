const std = @import("std");
const testing = std.testing;

// Zig only runs the tests of a file that a test block refers to. An unused import,
// even a pub one, is skipped without a word.
test {
    _ = @import("blocking.zig");
    _ = @import("integration.zig");
    _ = @import("init.zig");
    _ = @import("init_unit.zig");
    _ = @import("install.zig");
}

test "cchd test suite" {
    std.debug.print("\n🧪 CCHD Complete Test Suite\n", .{});
    std.debug.print("===========================\n\n", .{});

    // Ensure binary is built. We check for the binary's existence before running
    // tests to provide a better developer experience. If the binary is missing,
    // we automatically build it rather than failing with cryptic "file not found"
    // errors. This makes 'zig build test' work correctly even after a clean checkout.
    const allocator = testing.allocator;
    const binary_path = "./zig-out/bin/cchd";
    const file = std.fs.cwd().openFile(binary_path, .{}) catch {
        std.debug.print("📦 Building cchd binary...\n", .{});
        try runBuild(allocator);
        std.debug.print("✓ Build complete\n\n", .{});
        return;
    };
    file.close();

    std.debug.print("Running all tests...\n\n", .{});
}

fn runBuild(allocator: std.mem.Allocator) !void {
    const result = try std.process.Child.run(.{
        .allocator = allocator,
        .argv = &[_][]const u8{ "zig", "build" },
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    // Check build exit code and provide helpful error output. Build failures during
    // test runs are usually due to compilation errors in recent changes. By showing
    // the stderr output, we help developers quickly identify and fix the issue
    // rather than having to run 'zig build' separately to see the error.
    if (result.term.Exited != 0) {
        std.debug.print("Build failed:\n{s}\n", .{result.stderr});
        return error.BuildFailed;
    }
}
