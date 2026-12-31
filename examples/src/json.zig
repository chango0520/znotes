//! 对应文章: content/stdlib/json.smd

const std = @import("std");
const Io = std.Io;

test "parse struct with defaults" {
    const gpa = std.testing.allocator;
    const User = struct {
        name: []const u8,
        age: u32,
        admin: bool = false,
    };

    const input =
        \\{"name":"znotes","age":17,"extra":true}
    ;
    const parsed = try std.json.parseFromSlice(User, gpa, input, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    try std.testing.expectEqualStrings("znotes", parsed.value.name);
    try std.testing.expectEqual(@as(u32, 17), parsed.value.age);
    try std.testing.expectEqual(false, parsed.value.admin);
}

test "parse dynamic std.json.Value" {
    const gpa = std.testing.allocator;
    const raw =
        \\{"tool":"read","args":{"path":"main.zig"},"tags":["io","fs"]}
    ;

    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, raw, .{});
    defer parsed.deinit();

    const obj = parsed.value.object;
    try std.testing.expectEqualStrings("read", obj.get("tool").?.string);

    const args = obj.get("args").?.object;
    try std.testing.expectEqualStrings("main.zig", args.get("path").?.string);

    const tags = obj.get("tags").?.array;
    try std.testing.expectEqual(@as(usize, 2), tags.items.len);
    try std.testing.expectEqualStrings("io", tags.items[0].string);
}

test "stringify options and streaming" {
    const gpa = std.testing.allocator;
    const Item = struct {
        name: []const u8,
        note: ?[]const u8 = null,
    };
    const item: Item = .{ .name = "zig" };

    const compact = try std.json.Stringify.valueAlloc(gpa, item, .{
        .emit_null_optional_fields = false,
    });
    defer gpa.free(compact);
    try std.testing.expectEqualStrings("{\"name\":\"zig\"}", compact);

    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try std.json.Stringify.value(item, .{ .whitespace = .indent_2 }, &aw.writer);
    try std.testing.expect(std.mem.find(u8, aw.written(), "\n  \"name\": \"zig\"") != null);

    var aw2: Io.Writer.Allocating = .init(gpa);
    defer aw2.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw2.writer };
    try jw.beginObject();
    try jw.objectField("ok");
    try jw.write(true);
    try jw.endObject();
    try std.testing.expectEqualStrings("{\"ok\":true}", aw2.written());
}

const Point = struct {
    x: i32,
    y: i32,

    pub fn jsonStringify(self: Point, jw: *std.json.Stringify) !void {
        try jw.beginArray();
        try jw.write(self.x);
        try jw.write(self.y);
        try jw.endArray();
    }
};

test "custom jsonStringify" {
    const gpa = std.testing.allocator;
    const out = try std.json.Stringify.valueAlloc(gpa, Point{ .x = 3, .y = 4 }, .{});
    defer gpa.free(out);
    try std.testing.expectEqualStrings("[3,4]", out);
}
