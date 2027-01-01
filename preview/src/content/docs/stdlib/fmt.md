---
title: "std.fmt 与格式化输出：解析、说明符与自定义 Formatter"
description: "理清 Zig 0.17 格式化入口（std.mem.print、gpa.print、Io.Writer）、常用说明符速查、数字解析与零分配自定义 {f} Formatter。"
---

## 1. 格式化入口：按目标选，别再用旧 API

新版把格式化输出分散到了最自然的位置，记住这 4 个入口就够了：

| 目标 | 推荐写法 | 说明 |
| --- | --- | --- |
| 栈上定长缓冲 | `std.mem.print(&buf, fmt, args)` | 零堆分配，放不下返回 `error.NoSpaceLeft`（替代旧 `std.fmt.bufPrint`） |
| 堆上动态字符串 | `gpa.print(fmt, args)` | 返回 `[]u8`，记得 `defer gpa.free(...)`（替代旧 `std.fmt.allocPrint`） |
| 任意流 / 内存动态缓冲 | `writer.print(fmt, args)` | 对接 `File.Writer`、`Io.Writer.Allocating` 等 |
| 调试打印 | `std.debug.print(fmt, args)` | 直写 stderr，无缓冲、忽略错误 |

```zig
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
```

## 2. 常用格式说明符速查

Zig 在编译期检查占位符与参数数量/类型，**`{}` 默认格式符禁止直接用于切片和数组**：

| 说明符 | 作用 | 备注 |
| --- | --- | --- |
| `{s}` | 字符串 / `[]const u8` | 字节切片打印成文本 |
| `{d}` | 十进制数字 | 可加宽度/填充/精度，如 `{d:0>4}`、`{d:.2}` |
| `{x}` / `{X}` / `{o}` / `{b}` | 十六 / 八 / 二进制 | 加 `0x` 等前缀自己写字面量 |
| `{t}` | `enum` / `error` / `union` 标签名 | 替代 `{s}` + `@tagName` / `@errorName` |
| `{c}` / `{u}` | ASCII 字符 / Unicode 码点 | |
| `{?}` / `{!}` | optional / error union | 如 `{?d}` |
| `{*}` | 指针地址 | 打印类型为 `T@addr` |
| `{any}` | 任意类型（调试友好） | 数组/切片/结构体都能打 |
| `{f}` | 调用类型的 `format` 方法 | 新版自定义格式化必须用 `{f}` |
| `{q}` / `{qf}` | 带引号转义输出 | 日志、调试字符串边界好用 |
| `{B}` / `{Bi}` | 十进制 / 二进制字节大小 | 如 `KB` / `KiB` |

> 在 `print` 参数元组里直接写 `@intCast(...)`、`@bitCast(...)`、`@truncate(...)` 会因为缺少目标推断类型而编译报错，包一层 `@as(T, ...)` 即可。

## 3. 数字解析：`parseInt`、`parseUnsigned`、`parseFloat`

`std.fmt` 解析字符串非常直白——第二个参数是进制（传 `0` 会自动识别 `0x`/`0o`/`0b` 前缀）：

```zig
test "parse numbers" {
    try std.testing.expectEqual(@as(i32, -42), try std.fmt.parseInt(i32, "-42", 10));
    try std.testing.expectEqual(@as(u16, 8080), try std.fmt.parseUnsigned(u16, "8080", 10));
    try std.testing.expectEqual(@as(u32, 255), try std.fmt.parseInt(u32, "0xff", 0));

    const pi = try std.fmt.parseFloat(f64, "3.14");
    try std.testing.expectApproxEqAbs(@as(f64, 3.14), pi, 1e-6);

    try std.testing.expectError(error.InvalidCharacter, std.fmt.parseUnsigned(u16, "80x", 10));
    try std.testing.expectError(error.Overflow, std.fmt.parseUnsigned(u8, "300", 10));
}
```

- 解析用户输入时注意：前后带空白或换行会返回 `error.InvalidCharacter`，先 `std.mem.trim`；
- 在边界处把 `InvalidCharacter` / `Overflow` 映射成业务错误（如 `error.InvalidPort`），调用方更清楚怎么处理。

## 4. 自定义格式化：`pub fn format` + `{f}`

新版自定义格式化签名为 `pub fn format(self: T, w: *Io.Writer) Io.Writer.Error!void`（不再收 `comptime fmt` 和 `options`），调用时占位符必须写 **`{f}`**：

```zig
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
```

如果格式化需要额外上下文（比如查字符串表把整数句柄还原成路径），可以返回一个轻量 `Formatter` 结构体——零堆分配（实战例子见 [Zine 源码导读](/reading/zine/#pathname)）。
