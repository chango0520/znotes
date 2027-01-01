---
title: "std.json：结构体映射、动态 Value 与流式序列化"
description: "掌握 std.json.parseFromSlice、动态 std.json.Value、Stringify 选项与流式写入、自定义 jsonStringify 以及内存与安全边界。"
---

## 1. 强类型解析：`parseFromSlice`

利用 `comptime` 反射，`std.json` 可以直接把 JSON 映射到强类型结构体。返回值 `Parsed(T)` 自带内部 Arena，结束时只需一个 `defer parsed.deinit()`：

```zig
const std = @import("std");
const Io = std.Io;

test "parse struct with defaults" {
    const gpa = std.testing.allocator;
    const User = struct {
        name: []const u8,
        age: u32,
        admin: bool = false, // 缺省字段自动用默认值
    };

    const input =
        \\{"name":"znotes","age":17,"extra":true}
    ;
    const parsed = try std.json.parseFromSlice(User, gpa, input, .{
        .ignore_unknown_fields = true, // 消费外部 API 常用；本地配置建议 false 防拼写静默失效
    });
    defer parsed.deinit();

    try std.testing.expectEqualStrings("znotes", parsed.value.name);
    try std.testing.expectEqual(@as(u32, 17), parsed.value.age);
    try std.testing.expectEqual(false, parsed.value.admin);
}
```

常用解析选项：

- **`.ignore_unknown_fields`**：默认 `false`（遇到未知键报 `error.UnknownField`）。外部 API 易新增字段时设为 `true`；本地配置建议保持 `false`，让拼写错误直接报错。
- **`.allocate`**：默认 `.alloc_if_needed`，没转义的字符串会直接切片引用 `input` 原文。若 `input` 来自很快会被覆盖的缓冲区，改成 **`.alloc_always`** 让所有字符串都拷进 `parsed` 的 Arena。

> `parsed.value` 里的字符串切片在 `parsed.deinit()` 之后全部失效；需要长期保存某个字段时先 `gpa.dupe` 出来。

## 2. 动态 JSON：`std.json.Value`

字段结构不固定时，直接解析成 `std.json.Value`。它是一个 tagged union，包含 `.null`、`.bool`、`.integer`、`.float`、`.number_string`、`.string`、`.array`、`.object` 几种分支（其中 `.object` 是有序字符串映射，支持 `.get("key")`）：

```zig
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
```

处理不可信数据时，别直接 `.string` / `.integer` 硬取——先 `switch` 或检查标签，防止访问非活跃 union 分支触发 panic。

## 3. 序列化：`Stringify.value`、`valueAlloc` 与流式写入

旧版的 `std.json.stringify` / `stringifyAlloc` 已移除，现在统一走 `std.json.Stringify`：

```zig
test "stringify options and streaming" {
    const gpa = std.testing.allocator;
    const Item = struct {
        name: []const u8,
        note: ?[]const u8 = null,
    };
    const item: Item = .{ .name = "zig" };

    // 1) 直接分配成字符串 + 省略 null 可选字段
    const compact = try std.json.Stringify.valueAlloc(gpa, item, .{
        .emit_null_optional_fields = false,
    });
    defer gpa.free(compact);
    try std.testing.expectEqualStrings("{\"name\":\"zig\"}", compact);

    // 2) 美化缩进写入任意 Io.Writer
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try std.json.Stringify.value(item, .{ .whitespace = .indent_2 }, &aw.writer);
    try std.testing.expect(std.mem.find(u8, aw.written(), "\n  \"name\": \"zig\"") != null);

    // 3) 手动流式构建任意 JSON（不依赖结构体定义）
    var aw2: Io.Writer.Allocating = .init(gpa);
    defer aw2.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw2.writer };
    try jw.beginObject();
    try jw.objectField("ok");
    try jw.write(true);
    try jw.endObject();
    try std.testing.expectEqualStrings("{\"ok\":true}", aw2.written());
}
```

## 4. 自定义序列化：`jsonStringify`

结构体字段名默认必须与 JSON 键完全一致（没有重命名注解）。想控制输出格式或跳过内部字段时，声明 `pub fn jsonStringify`：

```zig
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
```

## 5. 踩坑与安全边界

1. **`parsed.deinit()` 后读字段**：所有切片都可能已悬垂；长久留存先 `dupe`。
2. **解析不可信输入不设总长上限**：`max_value_len` 只限制单个字符串值，不限制整体输入大小和嵌套深度；读取前务必先卡字节数（如 `readFileAlloc(..., .limited(N))`），防深层嵌套 `[]`/`{}` 导致内存膨胀。
3. **JSON 没有重命名属性**：字段名要和 JSON 键一致（非法 Zig 标识符用 `a@"b"` 写法，如 `@"error"`）；实在对不上就走 `std.json.Value` 手动映射。
4. **数值字符串隐式解析**：结构体目标字段是整数/浮点时，`std.json` 允许接受 `"2026"` 这种带引号的数字；需要严格 schema 时自行校验。
