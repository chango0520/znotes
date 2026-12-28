/// 内部业务子模块示例：供 root.zig 与 main.zig 复用
pub fn double(x: i32) i32 {
    return x * 2;
}

test "double" {
    const std = @import("std");
    try std.testing.expectEqual(@as(i32, 10), double(5));
}
