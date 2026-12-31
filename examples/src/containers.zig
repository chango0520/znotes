//! 对应文章: content/stdlib/containers.smd

const std = @import("std");

test "ArrayList unmanaged style" {
    const gpa = std.testing.allocator;

    var list: std.ArrayList(i32) = .empty;
    defer list.deinit(gpa);

    try list.ensureTotalCapacity(gpa, 4);
    try list.append(gpa, 10);
    try list.appendSlice(gpa, &.{ 20, 30 });
    try std.testing.expectEqual(@as(usize, 3), list.items.len);
    try std.testing.expectEqual(@as(?i32, 30), list.last());
    try std.testing.expectEqual(@as(i32, 30), list.pop().?);

    try std.testing.expectEqual(@as(i32, 10), list.swapRemove(0));
    list.clearRetainingCapacity();
    try std.testing.expectEqual(@as(usize, 0), list.items.len);
}

test "ArrayList fixed stack buffer" {
    var buf: [4]u8 = undefined;
    var list: std.ArrayList(u8) = .initBuffer(&buf);
    try list.appendBounded('z');
    try list.appendBounded('i');
    try list.appendBounded('g');
    try std.testing.expectEqualStrings("zig", list.items);
}

test "StringHashMap vs AutoHashMap" {
    const gpa = std.testing.allocator;

    const key = try gpa.dupe(u8, "zig");
    defer gpa.free(key);

    var map: std.StringHashMap(u32) = .init(gpa);
    defer map.deinit();
    try map.put(key, 17);

    const gop = try map.getOrPut("rust");
    if (!gop.found_existing) {
        gop.value_ptr.* = 0;
    }
    gop.value_ptr.* += 1;

    try std.testing.expectEqual(@as(?u32, 17), map.get("zig"));
    try std.testing.expectEqual(@as(?u32, 1), map.get("rust"));
}

test "getOrPut with temporary key" {
    const gpa = std.testing.allocator;
    var map: std.StringHashMap(u32) = .init(gpa);
    defer {
        var it = map.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        map.deinit();
    }

    const tmp_key = "temporary";
    const gop = try map.getOrPut(tmp_key);
    if (!gop.found_existing) {
        gop.key_ptr.* = gpa.dupe(u8, tmp_key) catch |err| {
            _ = map.remove(tmp_key);
            return err;
        };
        gop.value_ptr.* = 0;
    }
    gop.value_ptr.* += 1;
    try std.testing.expectEqual(@as(?u32, 1), map.get("temporary"));
}

test "array_hash_map preserves insertion order" {
    const gpa = std.testing.allocator;

    var map: std.array_hash_map.String(u32) = .empty;
    defer map.deinit(gpa);

    try map.put(gpa, "first", 1);
    try map.put(gpa, "second", 2);
    try map.put(gpa, "third", 3);

    try std.testing.expectEqual(@as(?u32, 2), map.get("second"));
    try std.testing.expectEqualStrings("first", map.keys()[0]);
    try std.testing.expectEqual(@as(u32, 3), map.values()[2]);
}

const CaseInsensitiveContext = struct {
    pub fn hash(_: @This(), key: []const u8) u64 {
        var h = std.hash.Wyhash.init(0);
        for (key) |ch| {
            const lower = std.ascii.toLower(ch);
            h.update(&.{lower});
        }
        return h.final();
    }

    pub fn eql(_: @This(), a: []const u8, b: []const u8) bool {
        return std.ascii.eqlIgnoreCase(a, b);
    }
};

test "custom case-insensitive HashMap context" {
    const gpa = std.testing.allocator;
    var map: std.HashMap([]const u8, u32, CaseInsensitiveContext, std.hash_map.default_max_load_percentage) = .init(gpa);
    defer map.deinit();

    try map.put("Content-Type", 1);
    try std.testing.expectEqual(@as(?u32, 1), map.get("content-type"));
}
