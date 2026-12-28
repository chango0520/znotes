/// 库模块入口：统一导出公共 API
pub const math = @import("math");

pub fn doublePlusOne(x: i32) i32 {
    return math.double(x) + 1;
}

test "doublePlusOne" {
    const std = @import("std");
    try std.testing.expectEqual(@as(i32, 11), doublePlusOne(5));
}
