---
title: "comptime 与泛型实战：三个真会用到的模式"
description: "不用宏、不用模板特化，用普通 Zig 代码在编译期完成查表生成、泛型容器和结构体反射打印。"
---

## 1. 我们要做什么，怎么用？

很多人听过 Zig 的 `comptime` 很强，但看完概念还是不知道**写项目时到底哪用得上**。这篇不讲花里胡哨的语法糖，直接带你写三个平时真会用到的小零件：

1. **`fastLower(b)`**：在编译期提前算好 ASCII 大小写转换表，运行时直接查数组下标。
2. **`RingBuf(T, cap)`**：一个固定容量、**零堆分配**的泛型环形队列（比如 `var q: RingBuf(u32, 2) = .{};`）。
3. **`dumpStruct(value, writer)`**：把结构体按字段名打印成 `{ name="zig", age=10, active=true }`，不用给每个类型手写一遍打印函数（适用范围有限，见模式三的说明）。

## 2. 提前看一眼用到的内建函数

这篇主打的是语言内建能力（不是 `std` 的外部模块），先混个脸熟：

| 关键字 / 内建 | 干什么用 |
|---|---|
| `comptime` | 要求某个参数、变量或表达式必须在**编译期**就算出来 |
| `@compileError("...")` | 条件不满足时主动让编译失败，并打印人能看懂的提示 |
| `@TypeOf(x)` | 拿到表达式 `x` 的编译期类型 |
| `@typeInfo(T)` | 读取类型 `T` 的内部结构（是结构体、枚举还是数组，有哪些字段） |
| `inline for` | 在编译期把循环展开，常用来遍历编译期才知道的类型/字段列表 |
| `@field(value, name)` | 根据编译期字符串 `name`，直接读取 `value` 的对应字段 |

至于测试用到的 `Io.Writer.Allocating`，前面 [std.Io](/stdlib/io/) 章节已经讲过，用来接住打印输出做断言。

## 3. 模式一：编译期生成查表

如果一张映射表的内容在运行前就完全确定（比如 ASCII 字符表、CRC 校验表、状态转移表），完全没必要在程序启动时 `for` 循环算一遍。

在 Zig 里，**顶层 `const` 的初始化块默认就是 `comptime` 的**，你只要像写普通函数一样用 `blk: { ... break :blk t; }` 把数组填好，算好的 256 个字节通常会以常量表的形式进可执行文件（具体形态由编译器决定，不保证）：

```zig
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
```

运行时调用 `fastLower('Z')`，通常就是一次极快的内存下标读取、无需分支判断；但这是优化结果的常见形态，不是语言保证——编译器也可能把它优化成别的等价形式。

## 4. 模式二：泛型容器 `RingBuf(T, cap)`

Zig 没有单独的 `template<typename T>` 或 `<T>` 泛型语法，它的做法特别朴素：**写一个普通的 Zig 函数，接收 `comptime T: type`，然后返回一个 `struct` 类型**。

下面这个环形队列还顺便演示了怎么用 `@compileError` 做参数防呆——如果谁不小心写了 `RingBuf(u32, 0)`，编译器会当场拦下并说明原因：

```zig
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
```

这种固定容量、不依赖任何 `Allocator` 的容器非常适合做模块内部缓冲：不管是在网络解析、日志队列还是嵌入式场景，都能零堆分配直接拿来用。

> **所有权提醒**：`RingBuf` 是值类型，拷贝一个队列就是把整个 `buf` 数组复制一份；元素 `T` 若是拥有资源的类型（堆切片、句柄等），`push` 满时拒绝写入还好，但 `pop` 取走后槽位里仍留着一份旧拷贝、队列被覆盖/丢弃时也不会替你释放——清理责任始终在调用方。这个实现适合 `T` 为值类型或外部拥有的借用。

## 5. 模式三：`@typeInfo` 反射打印结构体

写日志、做序列化（就像标准库 `std.json` 干的事）、或者校验配置结构时，经常想遍历一个结构体的所有字段。

> **避坑预警**：网上的老教程几乎都在写 `info.@"struct".fields`。从 **Zig 0.17 起**，`@typeInfo(T).@"struct"` 改成了 **SoA（结构体数组）布局**：字段名、类型、属性分别放在 `field_names`、`field_types`、`field_attrs` 三个等长切片里！

因为循环里每次拿到的字段名 `name` 和字段类型 `s.field_types[i]` 都不同，普通 `for` 循环跑不了，必须用 `inline for` 让编译器在编译期把它展开成一段段具体的字段打印代码：

```zig
/// 按字段打印结构体（零运行时类型标签）。
/// 范围有限：仅 []const u8 字段加引号且不做转义（值里有引号/换行会输出歧义）；
/// []u8、哨兵切片、optional 字符串、嵌套结构体、元组结构体都不在承诺范围内，
/// 它们会走 {any} 分支，输出未必是你想要的格式。
pub fn dumpStruct(value: anytype, writer: *Io.Writer) !void {
    const T = @TypeOf(value);
    const info = @typeInfo(T);
    if (info != .@"struct") @compileError("dumpStruct expects a struct");

    const s = info.@"struct";
    try writer.writeAll("{ ");
    // 字段名和字段类型都要求编译期已知，因此必须用 inline for 展开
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
```

这里也顺手复用了前面一直强调的解耦思路：**`dumpStruct` 只收 `*Io.Writer`**，所以既能直接打印到终端/文件，也能打印到内存流做测试。

注意上面注释里收窄的范围：它是个演示反射用法的最小实现，不是通用序列化器。真要打印任意结构，先想清字符串转义和嵌套/optional 等类型的处理，别直接把这个版本搬进生产日志。

## 6. 单元测试验证

把上面三个零件分别测一遍：

```zig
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
```

## 7. 什么时候该克制？

`comptime` 很香，但写项目时记得守两条底线：
1. **对外 API 尽量少用 `anytype`**：具体类型或接口（比如 `*Io.Writer`）能让读代码的人一眼明白怎么传参，编译报错也短得多。
2. **报错信息要写给人看**：用 `comptime` 检查输入不对时，第一时间 `@compileError("...")` 明确说清问题，别等后面展开几十行模板栈把人绕晕。
