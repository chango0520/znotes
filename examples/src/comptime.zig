//! 对应文章: content/advanced/comptime.smd
//! 由文章中的 zig 代码块按顺序组装: 补齐默认上下文 (std/Io/path), 去除重复 import。
//! 文章全部代码块均为完整可组装片段, 无跳过内容。

const std = @import("std");
const Io = std.Io;

// 顶层 const 初始化块本身就是 comptime，不用多写 comptime 关键字
const ascii_lower_table: [256]u8 = blk: {
    var t: [256]u8 = undefined;
    for (0..256) |i| {
        t[i] = if (i >= 'A' and i <= 'Z') @intCast(i + 32) else @intCast(i);
    }
    break :blk t;
};

fn fastLower(b: u8) u8 {
    return ascii_lower_table[b];
}

pub fn RingBuf(comptime T: type, comptime cap: usize) type {
    if (cap == 0) @compileError("RingBuf capacity must be > 0");
    return struct {
        const Self = @This();
        buf: [cap]T = undefined,
        head: usize = 0,
        len: usize = 0,

        pub fn push(self: *Self, item: T) bool {
            if (self.len == cap) return false;
            self.buf[(self.head + self.len) % cap] = item;
            self.len += 1;
            return true;
        }

        pub fn pop(self: *Self) ?T {
            if (self.len == 0) return null;
            const v = self.buf[self.head];
            self.head = (self.head + 1) % cap;
            self.len -= 1;
            return v;
        }
    };
}

/// 自动按字段打印任意结构体（零运行时类型标签）
pub fn dumpStruct(value: anytype, writer: *Io.Writer) !void {
    const T = @TypeOf(value);
    const info = @typeInfo(T);
    if (info != .@"struct") @compileError("dumpStruct expects a struct");

    const s = info.@"struct";
    try writer.writeAll("{ ");
    inline for (s.field_names, 0..) |name, i| {
        if (i > 0) try writer.writeAll(", ");
        try writer.print("{s}=", .{name});
        const fv = @field(value, name);
        if (s.field_types[i] == []const u8) {
            try writer.print("\"{s}\"", .{fv});
        } else {
            try writer.print("{any}", .{fv});
        }
    }
    try writer.writeAll(" }");
}

test "comptime lookup table" {
    try std.testing.expectEqual(@as(u8, 'z'), fastLower('Z'));
    try std.testing.expectEqual(@as(u8, 'a'), fastLower('a'));
    try std.testing.expectEqual(@as(u8, '9'), fastLower('9'));
}

test "generic RingBuf" {
    var q: RingBuf(u32, 2) = .{};
    try std.testing.expect(q.push(10));
    try std.testing.expect(q.push(20));
    try std.testing.expect(!q.push(30)); // 满了，返回 false
    try std.testing.expectEqual(@as(?u32, 10), q.pop());
    try std.testing.expect(q.push(30));
    try std.testing.expectEqual(@as(?u32, 20), q.pop());
    try std.testing.expectEqual(@as(?u32, 30), q.pop());
    try std.testing.expectEqual(@as(?u32, null), q.pop());
}

test "comptime struct dump" {
    const User = struct { name: []const u8, age: u8, active: bool };
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();

    try dumpStruct(User{ .name = "zig", .age = 10, .active = true }, &aw.writer);
    try std.testing.expectEqualStrings("{ name=\"zig\", age=10, active=true }", aw.written());
}
