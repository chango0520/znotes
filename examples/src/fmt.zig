//! 对应文章: content/stdlib/fmt.smd

const std = @import("std");
const Io = std.Io;

test "mem.print and gpa.print" {
    const gpa = std.testing.allocator;

    var buf: [64]u8 = undefined;
    const s = try std.mem.print(&buf, "{d:0>4} {x} {b}", .{ 7, 255, 5 });
    try std.testing.expectEqualStrings("0007 ff 101", s);

    const owned = try gpa.print("user={s},id={d}", .{ "zig", 42 });
    defer gpa.free(owned);
    try std.testing.expectEqualStrings("user=zig,id=42", owned);
}

test "parse numbers" {
    try std.testing.expectEqual(@as(i32, -42), try std.fmt.parseInt(i32, "-42", 10));
    try std.testing.expectEqual(@as(u16, 8080), try std.fmt.parseUnsigned(u16, "8080", 10));
    try std.testing.expectEqual(@as(u32, 255), try std.fmt.parseInt(u32, "0xff", 0));

    const pi = try std.fmt.parseFloat(f64, "3.14");
    try std.testing.expectApproxEqAbs(@as(f64, 3.14), pi, 1e-6);

    try std.testing.expectError(error.InvalidCharacter, std.fmt.parseUnsigned(u16, "80x", 10));
    try std.testing.expectError(error.Overflow, std.fmt.parseUnsigned(u8, "300", 10));
}

const Vec2 = struct {
    x: i32,
    y: i32,

    pub fn format(self: Vec2, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("({d},{d})", .{ self.x, self.y });
    }
};

test "custom formatter with {f}" {
    var buf: [32]u8 = undefined;
    const s = try std.mem.print(&buf, "pos={f}", .{Vec2{ .x = 3, .y = 4 }});
    try std.testing.expectEqualStrings("pos=(3,4)", s);
}
