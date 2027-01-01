//! 对应文章: content/stdlib/process.smd

const std = @import("std");

test "process.run captures stdout and checks term" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const res = try std.process.run(gpa, io, .{
        .argv = &.{ "sh", "-c", "printf 'hello zig\\n'" },
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    try std.testing.expect(res.term.success());
    try std.testing.expectEqualStrings("hello zig", std.mem.trimEnd(u8, res.stdout, "\r\n"));
}

test "process.run with env whitelist, limits and timeout" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("APP_GREETING", "hi");
    try env.put("PATH", "/usr/local/bin:/usr/bin:/bin");

    const res = try std.process.run(gpa, io, .{
        .argv = &.{ "sh", "-c", "printf '%s' \"$APP_GREETING\"" },
        .environ_map = &env,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
        .timeout = .{ .duration = .{
            .raw = .fromMilliseconds(2000),
            .clock = .awake,
        } },
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    try std.testing.expectEqualStrings("hi", res.stdout);

    try std.testing.expectError(error.FileNotFound, std.process.run(gpa, io, .{
        .argv = &.{"definitely-no-such-program-znotes"},
    }));
}

test "process.spawn pipes stdin and reads stdout" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var child = try std.process.spawn(io, .{
        .argv = &.{"sort"},
        .stdin = .pipe,
        .stdout = .pipe,
    });
    defer child.kill(io);

    try child.stdin.?.writeStreamingAll(io, "pear\napple\nfig\n");
    child.stdin.?.close(io);
    child.stdin = null;

    var rbuf: [1024]u8 = undefined;
    var sr = child.stdout.?.reader(io, &rbuf);
    const out = try sr.interface.allocRemaining(gpa, .limited(64 * 1024));
    defer gpa.free(out);

    const term = try child.wait(io);
    try std.testing.expect(term.success());
    try std.testing.expectEqualStrings("apple\nfig\npear\n", out);
}
