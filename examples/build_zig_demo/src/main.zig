const std = @import("std");
const my_app = @import("my_app");
const math = @import("math");
const config = @import("config");

// 由 csrc/helper.c 提供实现，需要 exe_mod.link_libc = true
extern fn c_add(a: c_int, b: c_int) c_int;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const v = math.double(c_add(2, 3));
    std.debug.print("app={s} v={d} argc={d}\n", .{ config.app_name, v, args.len });
}

test "c_add and lib module work together" {
    try std.testing.expectEqual(@as(i32, 10), math.double(c_add(2, 3)));
    try std.testing.expectEqual(@as(i32, 11), my_app.doublePlusOne(5));
    try std.testing.expect(config.app_name.len > 0);
}
