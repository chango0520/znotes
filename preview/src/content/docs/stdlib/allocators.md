---
title: "分配器实战：选型、生命周期与防泄漏"
description: "分清 SafeAllocator、ArenaAllocator、FixedBufferAllocator 与 BufferFirstAllocator 的使用场景与所有权惯例。"
---

<div id="overview" class="legacy-anchor"></div>

## 1. 核心原则：选对分配器比抠细节更重要

Zig 没有 GC，但也不是让你到处手写 `malloc/free`——它的解法是**按生命周期选分配器**：

| 分配器 | 什么时候用 | 怎么释放 |
|---|---|---|
| `init.gpa` / `SafeAllocator` | 生命周期不整齐、长期存活的数据；调试查泄漏 | 每次 `alloc`/`create` 配对 `free`/`destroy` |
| `ArenaAllocator` | **一批对象同生共死**（一次 HTTP 请求、解析一棵 AST） | 结束时一个 `arena.deinit()` 全清 |
| `FixedBufferAllocator` | 栈上/静态小缓冲，热路径或嵌入式零系统调用 | 一般无需逐个释放（丢弃缓冲即可）；只有释放最近一次分配才能回收空间 |
| `BufferFirstAllocator` | 优先用栈缓冲，不够时自动回退到堆分配器 | 每次分配都通过它逐个 `free`，没有「整体清理」 |
| `std.testing.allocator` | 单元测试专用，自带泄漏检测 | 测完自动报泄漏并让测试失败 |

此外还有 `std.heap.page_allocator`（直接走 OS 页分配，适合做底层 backing）、`std.heap.smp_allocator`（ReleaseFast 高性能多线程通用分配器）与 `std.heap.c_allocator`（需链接 libc）。`std.mem.Allocator` 本身是 `*anyopaque` + vtable 接口，原理见 [语法速查：*anyopaque](/znotes/preview/syntax/#anyopaque)。

<div id="safe" class="legacy-anchor"></div>

## 2. `SafeAllocator`：开发期抓泄漏神器

在 `main(init: std.process.Init)` 里直接拿 `init.gpa` 就行（Debug / ReleaseSafe 下它本身就是 `SafeAllocator`，退出时自动检查泄漏）；写独立模块或需要拿到泄漏计数时，可以自己建一个：

```zig
const std = @import("std");

test "SafeAllocator leak check" {
    // 0.17 起用 SafeAllocator 替代 DebugAllocator（不再是泛型，显式传 backing allocator）
    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    // deinit() 返回泄漏数量（usize），不再是 .ok / .leak 枚举
    defer std.debug.assert(safe.deinit() == 0);
    const a = safe.allocator();

    const buf = try a.alloc(u32, 4);
    defer a.free(buf);
    buf[0] = 99;
    try std.testing.expectEqual(@as(u32, 99), buf[0]);
}
```

> **版本变更提示**：Zig 0.17 起 `std.heap.DebugAllocator` 已被标记弃用（更早版本叫 `GeneralPurposeAllocator`），推荐统一改用 `std.heap.SafeAllocator`；它始终是线程安全的。取舍在于性能：它带安全检查、不复用已释放内存，比普通分配器慢，所以热路径上慎用；但它不是「只能调试」——safe 构建下 `init.gpa` 本身就是它，生产环境跑 ReleaseSafe 时用的正是这一套。日常直接用 `init.gpa`，让构建模式替你选即可。

<div id="arena" class="legacy-anchor"></div>

## 3. `ArenaAllocator`：一把梭释放的快乐

只要一批内存的结束时间相同，就别逐个 `free` 了，交给 `ArenaAllocator`：

```zig
test "ArenaAllocator batch free" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit(); // 一次释放期间所有申请
    const a = arena.allocator();

    // 0.17 起推荐直接调分配器的 print 方法，替代旧的 std.fmt.allocPrint
    const s1 = try a.print("user-{d}", .{1});
    const s2 = try a.print("user-{d}", .{2});
    try std.testing.expectEqualStrings("user-1", s1);
    try std.testing.expectEqualStrings("user-2", s2);

    // 若是在循环里复用（如每轮请求）：保留底层块，减少向系统反复申请
    _ = arena.reset(.retain_capacity);
    // 注意: reset 之后 s1/s2 全部失效, 不能再读; 下一轮重新申请
}
```

> 在 `main(init)` 中已经内置了一个进程级 `init.arena.allocator()`，整个程序退出时由运行时统一清理，**不要手动对它调 `deinit()`**。线程安全方面分清三者：`init.gpa` 和 `init.arena` 文档标注为线程安全，可以跨线程共享；`init.environ_map` 不是，别在多线程里并发读写它。自己建的 `ArenaAllocator` 默认也不是线程安全的，每个线程一份或自己加锁。

<div id="fba" class="legacy-anchor"></div>

## 4. `FixedBufferAllocator` 与 `BufferFirstAllocator`

性能热点或明确知道上限的小场景，直接在栈上开数组托管：

```zig
test "FixedBufferAllocator no heap" {
    var backing: [128]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&backing);
    const a = fba.allocator();

    const data = try a.alloc(u8, 64);
    @memset(data, 'Z');
    try std.testing.expectEqual(@as(u8, 'Z'), data[63]);

    // 放不下直接返回 error.OutOfMemory，绝不会偷偷去堆上申请
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 128));
}
```

`FixedBufferAllocator` 的释放规则很原始：只有释放**最近一次**分配才能把空间还回来（内部就是个偏移指针往回退），释放更早的分配什么都不回收；默认的 `allocator()` 接口也不是线程安全的（需要时用 `threadSafeAllocator()`）。所以它适合「整批申请、整批丢弃」，不适合长生命周期的反复 alloc/free。

如果“大多数情况栈上放得下，偶尔超长允许回退到堆”，用 Zig 0.17 新增的 `BufferFirstAllocator`（取代已移除的 `stackFallback`）：

```zig
test "BufferFirstAllocator stack then heap" {
    var stack_buf: [64]u8 = undefined;
    var bfa: std.heap.BufferFirstAllocator = .init(&stack_buf, std.testing.allocator);
    const a = bfa.allocator();

    // 小分配落在栈缓冲内
    const small = try a.alloc(u8, 16);
    defer a.free(small);
    try std.testing.expect(@intFromPtr(small.ptr) >= @intFromPtr(&stack_buf));
    try std.testing.expect(@intFromPtr(small.ptr) < @intFromPtr(&stack_buf) + stack_buf.len);

    // 超过栈缓冲的大分配回退到堆, 指针落在缓冲之外
    const big = try a.alloc(u8, 256);
    defer a.free(big);
    try std.testing.expect(@intFromPtr(big.ptr) < @intFromPtr(&stack_buf) or
        @intFromPtr(big.ptr) >= @intFromPtr(&stack_buf) + stack_buf.len);
    @memset(big, 'B');
    try std.testing.expectEqual(@as(u8, 'B'), big[255]);
}
```

释放时没有「整体清理」这回事：**每次分配都要通过同一个 `BufferFirstAllocator` 逐个 `free`**。落在栈缓冲内的分配 `free` 起来很廉价，但回退到堆的那部分不 `free` 就是实打实的泄漏——你并不知道哪次分配落在哪边，所以无条件都 `free`。

<div id="ownership" class="legacy-anchor"></div>

## 5. 所有权惯例与踩坑

```zig
// 惯例：返回值拥有堆内存时，函数名带上 Alloc 后缀，提醒调用方负责 free
fn makeGreetingAlloc(gpa: std.mem.Allocator, name: []const u8) ![]u8 {
    return gpa.print("hi, {s}!", .{name});
}

test "ownership convention" {
    const gpa = std.testing.allocator;
    const msg = try makeGreetingAlloc(gpa, "zig");
    defer gpa.free(msg);
    try std.testing.expectEqualStrings("hi, zig!", msg);
}
```

1. **别返回指向局部变量/栈 buffer 的切片**：函数一返回就悬垂（UB），要返回字符串就传 `gpa` 并 `dupe` 或 `gpa.print`。
2. **谁分配谁释放**：`ArrayList` / `StringHashMap` 这类容器**不会替你释放元素里嵌套的堆切片**，除非你明确用 Arena 兜底或自己遍历 `free`。
3. **`std.process.exit()` 不跑 `defer`**：正常返回（`return` 或错误传播）才会触发 `defer` 和泄漏检测。
