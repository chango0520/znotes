//! 对应文章: content/stdlib/mem.smd

const std = @import("std");

test "mem compare, search and trim" {
    const raw = "  hello, zig!\r\n";
    const s = std.mem.trim(u8, raw, " \t\r\n");

    try std.testing.expectEqualStrings("hello, zig!", s);
    try std.testing.expect(std.mem.eql(u8, s, "hello, zig!"));
    try std.testing.expectEqual(std.math.Order.lt, std.mem.order(u8, "abc", "abd"));

    try std.testing.expect(std.mem.startsWith(u8, s, "hello"));
    try std.testing.expect(std.mem.endsWith(u8, s, "zig!"));
    try std.testing.expectEqual(@as(?usize, 7), std.mem.find(u8, s, "zig"));
    try std.testing.expectEqual(@as(?usize, 5), std.mem.findScalar(u8, s, ','));

    try std.testing.expectEqualStrings("zig!", std.mem.trimStart(u8, "   zig!", " "));
    try std.testing.expectEqualStrings("zig", std.mem.trimEnd(u8, "zig\r\n", "\r\n"));
}

test "split vs tokenize" {
    const raw = "alpha, beta,,gamma";

    var tok = std.mem.tokenizeAny(u8, raw, ", ");
    try std.testing.expectEqualStrings("alpha", tok.next().?);
    try std.testing.expectEqualStrings("beta", tok.next().?);
    try std.testing.expectEqualStrings("gamma", tok.next().?);
    try std.testing.expect(tok.next() == null);

    var sp = std.mem.splitScalar(u8, "a,,b", ',');
    try std.testing.expectEqualStrings("a", sp.next().?);
    try std.testing.expectEqualStrings("", sp.next().?);
    try std.testing.expectEqualStrings("b", sp.next().?);
    try std.testing.expect(sp.next() == null);
}

test "concat, join, replaceOwned and span" {
    const gpa = std.testing.allocator;

    const c = try std.mem.concat(gpa, u8, &.{ "zig", "-", "0.17" });
    defer gpa.free(c);
    try std.testing.expectEqualStrings("zig-0.17", c);

    const j = try std.mem.join(gpa, ", ", &.{ "a", "b", "c" });
    defer gpa.free(j);
    try std.testing.expectEqualStrings("a, b, c", j);

    const r = try std.mem.replaceOwned(u8, gpa, "foo bar foo", "foo", "zig");
    defer gpa.free(r);
    try std.testing.expectEqualStrings("zig bar zig", r);

    const cstr: [*:0]const u8 = "hello";
    try std.testing.expectEqualStrings("hello", std.mem.span(cstr));
}

test "std.ascii helpers" {
    try std.testing.expect(std.ascii.eqlIgnoreCase("Content-Type", "content-type"));
    try std.testing.expectEqual(@as(?usize, 6), std.ascii.findIgnoreCase("Hello ZIG", "zig"));
    try std.testing.expect(std.ascii.isWhitespace('\t'));
}

test "readInt and writeInt" {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, 0x01020304, .big);
    try std.testing.expectEqualSlices(u8, &.{ 0x01, 0x02, 0x03, 0x04 }, &buf);
    try std.testing.expectEqual(@as(u32, 0x01020304), std.mem.readInt(u32, &buf, .big));
}
