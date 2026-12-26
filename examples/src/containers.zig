//! 对应文章: content/stdlib/containers.smd
//! 由文章中的 zig 代码块按顺序组装: 补齐默认上下文 (std), 去除重复 import。
//! 文章全部代码块均为完整 test, 无跳过内容。
//! 注意: 文章正文称 AutoHashMap([]const u8, V) "按指针地址比较", 实际 0.17.1
//! 直接 @compileError (见报告), 代码块本身无此用法, 未改动。

const std = @import("std");

test "ArrayList unmanaged style" {
    const gpa = std.testing.allocator;

    var list: std.ArrayList(i32) = .empty;
    defer list.deinit(gpa); // 每次需要分配的操作都显式传 gpa

    try list.append(gpa, 10);
    try list.appendSlice(gpa, &.{ 20, 30 });
    try std.testing.expectEqual(@as(usize, 3), list.items.len);
    try std.testing.expectEqual(@as(i32, 30), list.pop().?);
}

test "StringHashMap vs AutoHashMap" {
    const gpa = std.testing.allocator;

    // 若 key 来自临时缓冲/文件按行读取，必须先 dupe，且让 key 活得比 map 更久（LIFO 逆序释放）
    const key = try gpa.dupe(u8, "zig");
    defer gpa.free(key);

    var map: std.StringHashMap(u32) = .init(gpa);
    defer map.deinit();
    try map.put(key, 17);

    // 高频“查不到就插入并修改”推荐 getOrPut，只做一次哈希
    const gop = try map.getOrPut("rust");
    if (!gop.found_existing) {
        gop.value_ptr.* = 0;
    }
    gop.value_ptr.* += 1;

    try std.testing.expectEqual(@as(?u32, 17), map.get("zig"));
    try std.testing.expectEqual(@as(?u32, 1), map.get("rust"));
}

test "std.mem split and trim" {
    const raw = "  alpha, beta,,gamma \n";
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");

    // splitScalar 保留空段；tokenizeAny 跳过连续分隔符
    var it = std.mem.tokenizeAny(u8, trimmed, ", ");
    var count: usize = 0;
    while (it.next()) |tok| : (count += 1) {
        if (count == 0) try std.testing.expectEqualStrings("alpha", tok);
        if (count == 1) try std.testing.expectEqualStrings("beta", tok);
        if (count == 2) try std.testing.expectEqualStrings("gamma", tok);
    }
    try std.testing.expectEqual(@as(usize, 3), count);
}

test "std.json parse and stringify" {
    const gpa = std.testing.allocator;
    const Config = struct {
        name: []const u8,
        port: u16,
        debug: bool = false, // 缺省字段自动用默认值
    };

    const input =
        \\{"name":"znotes","port":1990}
    ;
    const parsed = try std.json.parseFromSlice(Config, gpa, input, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    try std.testing.expectEqualStrings("znotes", parsed.value.name);
    try std.testing.expectEqual(@as(u16, 1990), parsed.value.port);
    try std.testing.expectEqual(false, parsed.value.debug);

    // 序列化：直接对接 Io.Writer.Allocating
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try std.json.Stringify.value(parsed.value, .{}, &aw.writer);
    try std.testing.expect(std.mem.find(u8, aw.written(), "\"port\":1990") != null);
}
