//! 对应文章: content/stdlib/testing.smd
//! 由文章中的 zig 代码块按顺序组装: 补齐默认上下文 (std/Io), 去除重复 import。
//! 第 7 节的 sh 命令块不是 zig 代码, 跳过; 其余全部为完整 test/函数。

const std = @import("std");
const Io = std.Io;

test "string and slice assertions" {
    try std.testing.expectEqualStrings("znotes-docs", "znotes-docs");
    try std.testing.expectStringStartsWith("znotes-docs", "znotes-");
    try std.testing.expectStringEndsWith("znotes-docs", "docs");
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, &.{ 1, 2, 3 });
    try std.testing.expectFmt("port=8080", "port={d}", .{8080});
    try std.testing.expect(1 + 1 == 2);
}

pub fn parsePort(raw: []const u8) !u16 {
    if (raw.len == 0) return error.Empty;
    if (raw[0] == '-') return error.Negative;
    return std.fmt.parseUnsigned(u16, raw, 10);
}

test "table driven parsePort" {
    const Case = struct {
        input: []const u8,
        expected: ?u16 = null,
        expected_error: ?anyerror = null,
    };
    const cases = [_]Case{
        .{ .input = "8080", .expected = 8080 },
        .{ .input = "0", .expected = 0 },
        .{ .input = "", .expected_error = error.Empty },
        .{ .input = "-1", .expected_error = error.Negative },
        .{ .input = "70000", .expected_error = error.Overflow },
        .{ .input = "abc", .expected_error = error.InvalidCharacter },
    };

    for (cases, 0..) |c, i| {
        // 失败时把 case 序号和输入打出来, 否则只看到同一行断言, 不知道挂的是哪组
        errdefer std.debug.print("case {d} failed: input=\"{s}\"\n", .{ i, c.input });
        if (c.expected_error) |expected_err| {
            try std.testing.expectError(expected_err, parsePort(c.input));
        } else {
            try std.testing.expectEqual(c.expected.?, try parsePort(c.input));
        }
    }
}

test "in-memory io test" {
    const gpa = std.testing.allocator;
    var reader = Io.Reader.fixed("hello\nworld\n");
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    while (try reader.takeDelimiter('\n')) |line| {
        try aw.writer.print("[{s}]", .{line});
    }
    try std.testing.expectEqualStrings("[hello][world]", aw.written());
}

test "tmpDir file test" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "zig\n" });
    const data = try tmp.dir.readFileAlloc(io, "notes.txt", gpa, .limited(1024));
    defer gpa.free(data);

    try std.testing.expectEqualStrings("zig\n", data);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, data, "\n"), '\n');
    try std.testing.expectEqualStrings("zig", lines.next().?);
    try std.testing.expectEqual(null, lines.next());
}

fn buildMessage(gpa: std.mem.Allocator, name: []const u8) ![]u8 {
    const copy = try gpa.dupe(u8, name);
    defer gpa.free(copy);
    return gpa.print("hello, {s}!", .{copy});
}

fn testBuildMessage(gpa: std.mem.Allocator) !void {
    const msg = try buildMessage(gpa, "zig");
    defer gpa.free(msg);
    try std.testing.expectEqualStrings("hello, zig!", msg);
}

test "all allocation failures are handled" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, testBuildMessage, .{});
}

test "failing allocator returns OutOfMemory" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .fail_index = 0, // 第一次分配就失败
    });
    const gpa = failing.allocator();
    try std.testing.expectError(error.OutOfMemory, gpa.alloc(u8, 8));
}

fn isExpired(now_ms: u64, issued_ms: u64, ttl_ms: u64) bool {
    return now_ms >= issued_ms and now_ms - issued_ms > ttl_ms;
}

test "pure function avoids clock dependency" {
    try std.testing.expect(isExpired(2000, 1000, 500));
    try std.testing.expect(!isExpired(1400, 1000, 500));
    try std.testing.expect(!isExpired(500, 1000, 500));
}
