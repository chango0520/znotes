---
title: "std.mem 与 std.ascii：切片、字符串与字节操作"
description: "掌握 Zig 的零分配切片语义：比较、查找、切分 vs 分词、拼接替换、大小写不敏感 ASCII 工具，以及字节序读写。"
---

## 1. 心智模型：字符串就是 `[]const u8`

Zig 没有内建 `String` 类，字符串本质是只读字节切片 `[]const u8`。因此字符串操作全部是 `std.mem` 里的通用切片函数，第一个参数通常传元素类型 `u8`：

- **默认零分配**：`trim`、`split`、`tokenize`、`find` 都只返回原切片的下标或子视图，结果只在原切片存活期内有效；
- **显式分配**：会构造新字节缓冲的函数（`concat`、`join`、`replaceOwned`）都显式收 `Allocator`，返回值归调用方释放。

## 2. 比较、查找与裁剪

Zig **禁止用 `==` 比较两个切片**（会直接编译报错），内容相等统一用 `std.mem.eql`：

```zig
const std = @import("std");

test "mem compare, search and trim" {
    const raw = "  hello, zig!\r\n";
    const s = std.mem.trim(u8, raw, " \t\r\n");

    try std.testing.expectEqualStrings("hello, zig!", s);
    try std.testing.expect(std.mem.eql(u8, s, "hello, zig!"));
    try std.testing.expectEqual(std.math.Order.lt, std.mem.order(u8, "abc", "abd"));

    try std.testing.expect(std.mem.startsWith(u8, s, "hello"));
    try std.testing.expect(std.mem.endsWith(u8, s, "zig!"));
    try std.testing.expectEqual(@as(?usize, 7), std.mem.find(u8, s, "zig"));
    try std.testing.expectEqual(@as(?usize, 5), std.mem.findScalar(u8, s, ','));

    // 只裁剪首或尾用 trimStart / trimEnd（旧版 trimLeft / trimRight 已改名）
    try std.testing.expectEqualStrings("zig!", std.mem.trimStart(u8, "   zig!", " "));
    try std.testing.expectEqualStrings("zig", std.mem.trimEnd(u8, "zig\r\n", "\r\n"));
}
```

## 3. 切分 `split` vs 分词 `tokenize`

这两组函数长得像，语义完全不同：

| 函数 | 是否保留空段 | 分隔符语义 | 典型场景 |
| --- | --- | --- | --- |
| `splitScalar(u8, s, ',')` | 保留 | 单个字节 | 按列拆分（`"a,,b"` → `a`, `""`, `b`） |
| `splitSequence(u8, s, "\r\n")` | 保留 | 完整子串 | 按固定多字节分隔符拆分 |
| `tokenizeScalar(u8, s, ' ')` | 跳过 | 单个字节 | 拆命令行空白、忽略多余空格 |
| `tokenizeAny(u8, s, ", ")` | 跳过 | 集合中任一字节 | 拆脏分隔符文本 |

```zig
test "split vs tokenize" {
    const raw = "alpha, beta,,gamma";

    var tok = std.mem.tokenizeAny(u8, raw, ", ");
    try std.testing.expectEqualStrings("alpha", tok.next().?);
    try std.testing.expectEqualStrings("beta", tok.next().?);
    try std.testing.expectEqualStrings("gamma", tok.next().?);
    try std.testing.expect(tok.next() == null);

    var sp = std.mem.splitScalar(u8, "a,,b", ',');
    try std.testing.expectEqualStrings("a", sp.next().?);
    try std.testing.expectEqualStrings("", sp.next().?);
    try std.testing.expectEqualStrings("b", sp.next().?);
    try std.testing.expect(sp.next() == null);
}
```

> `splitScalar(u8, line, ',')` **不是 CSV 解析器**——它不处理引号里的逗号和转义引号，真要解析 CSV 得用状态机或专门的库。

## 4. 拼接、替换与 C 字符串

运行期拼串用 `concat` / `join`，替换用 `replaceOwned`（无分配场景可先算 `replacementSize` 再调 `replace`），C 的以 `0` 结尾指针转切片用 `std.mem.span`：

```zig
test "concat, join, replaceOwned and span" {
    const gpa = std.testing.allocator;

    const c = try std.mem.concat(gpa, u8, &.{ "zig", "-", "0.17" });
    defer gpa.free(c);
    try std.testing.expectEqualStrings("zig-0.17", c);

    const j = try std.mem.join(gpa, ", ", &.{ "a", "b", "c" });
    defer gpa.free(j);
    try std.testing.expectEqualStrings("a, b, c", j);

    const r = try std.mem.replaceOwned(u8, gpa, "foo bar foo", "foo", "zig");
    defer gpa.free(r);
    try std.testing.expectEqualStrings("zig bar zig", r);

    const cstr: [*:0]const u8 = "hello";
    try std.testing.expectEqualStrings("hello", std.mem.span(cstr));
}
```

## 5. `std.ascii`：只针对 0–127 字节的文本工具

忽略大小写比较、查找和转换都在 `std.ascii` 里（`0.17` 中 `findIgnoreCase` 已彻底替代旧的 `indexOfIgnoreCase`）：

```zig
test "std.ascii helpers" {
    try std.testing.expect(std.ascii.eqlIgnoreCase("Content-Type", "content-type"));
    try std.testing.expectEqual(@as(?usize, 6), std.ascii.findIgnoreCase("Hello ZIG", "zig"));
    try std.testing.expect(std.ascii.isWhitespace('\t'));
}
```

> `std.ascii` 只处理 ASCII 字节（0–127），不会对中文或带重音的 UTF-8 字符做大小写折叠。

## 6. 字节序读写与 `Allocator` 接口

- **跨平台整数字节读写**：别把网络字节直接 `@ptrCast` 成整数指针，用 `std.mem.readInt` / `std.mem.writeInt` 显式指定 `.big` / `.little`（见 [二进制协议与内存布局](/advanced/binary-layout/#endian)）。
- **`std.mem.Allocator` 本身**：也是个典型的 `*anyopaque` + vtable 接口（`ptr: *anyopaque` + `vtable: *const VTable`），原理见 [语法速查：*anyopaque](/syntax/#anyopaque)。

```zig
test "readInt and writeInt" {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, 0x01020304, .big);
    try std.testing.expectEqualSlices(u8, &.{ 0x01, 0x02, 0x03, 0x04 }, &buf);
    try std.testing.expectEqual(@as(u32, 0x01020304), std.mem.readInt(u32, &buf, .big));
}
```
