---
title: "std.Io 结构化并发与取消模型"
description: "用 io.async、Io.Group、Io.Select、Io.Queue 与取消保护/取消点，把并发任务和 error.Canceled 管得清清楚楚。"
---

> 完整可编译代码见仓库 `examples/src/io_concurrency.zig`（含 5 个单元测试）。

前面 [并发实战](/stdlib/concurrency/) 用 OS 线程和锁手搓了线程池，[数据结构实战](/stdlib/data-structures/) 也反复提醒 `error.Canceled` 不是关闭。但日常写业务时，优先应该直接用 **`std.Io` 自带的结构化并发原语**——同一套代码能对接不同底层调度器，而且任务生命周期天然有边界。

## 1. `io.async` 与 `io.concurrent` 怎么选？

| API | 保证什么 | 失败可能 | 适用场景 |
|---|---|---|---|
| `io.async(fn, args)` | **可能**并发，也可能当前线程同步执行 | 不因并发资源不足失败 | 绝大多数业务（最便携） |
| `io.concurrent(fn, args)` | **保证**独立并发单元 | 可能返回 `error.ConcurrencyUnavailable` | 必须真并行/防互相阻塞的场景 |

**铁律**：启动 `future` 后立刻挂上 `defer _ = fut.cancel(io);`，防止中间提前 `return` 泄漏未完成的任务。

```zig
pub fn runAsync(io: Io) u32 {
    var fut = io.async(computeSquare, .{7});
    // 提前返回时兜底取消，不泄漏异步任务
    defer _ = fut.cancel(io);

    return fut.await(io);
}
```

> **后端提示**：Linux 上日常学习与业务建议优先使用默认的 `init.io` 或 `std.Io.Threaded`。如果选用实验性 `Evented` 后端，先跑一遍网络和取消用例确认当前版本没有平台回归。

## 2. `Io.Group`：批量无返回值任务组

要并发跑一批同生命周期的任务并等它们全部结束，用 `Io.Group`：

```zig
var sum: std.atomic.Value(u32) = .init(0);
var group: Io.Group = .init;
defer group.cancel(io);

for (1..6) |i| {
    group.async(io, struct {
        fn add(acc: *std.atomic.Value(u32), n: u32) void {
            _ = acc.fetchAdd(n, .monotonic);
        }
    }.add, .{ &sum, @as(u32, @intCast(i)) });
}

try group.await(io); // 1 + 2 + 3 + 4 + 5 = 15
```

`group.await(io)` 等待组内任务收束；如果中途被取消或提前退出，`defer group.cancel(io)` 会统一兜底。

## 3. `Io.Select`：竞速与按完成顺序收集

做超时兜底、多源竞速或扇出聚合时，最想要的是「谁先做完先处理谁」。`Io.Select(UnionType)` 用一个 `tagged union` 收敛多路结果：

```zig
const Outcome = union(enum) {
    fast: Io.Cancelable!u32,
    slow: Io.Cancelable!u32,
};

var buf: [2]Outcome = undefined;
var select: Io.Select(Outcome) = .init(io, &buf);
defer select.cancelDiscard();

select.async(.fast, slowWork, .{ io, 5, 11 });
select.async(.slow, slowWork, .{ io, 40, 99 });

// 先拿第一个完成的任务结果，其余任务交给 defer select.cancelDiscard() 取消并丢弃
const first = try select.await();
switch (first) {
    .fast => |res| _ = try res,
    .slow => |res| _ = try res,
}
```

需要把剩下的任务结果也收齐时，用 `select.cancel()` 或循环 `select.await()` / `awaitMany`；只关心最快那个就直接 `defer select.cancelDiscard()`。

## 4. `Io.Queue(T)`：开箱即用的有界 FIFO 队列

标准库已经内置了支持取消、带排空语义的有界 FIFO 队列 `Io.Queue(T)`，日常写生产者-消费者不用每次重造轮子（想看底层条件变量原理可以回看 [数据结构实战](/stdlib/data-structures/)）：

```zig
var backing: [4]u32 = undefined;
var q: Io.Queue(u32) = .init(&backing);

try q.putOne(io, 10);
try q.putOne(io, 20);
q.close(io);

// close 后已入队元素仍按 FIFO 顺序排空，彻底空了才返回 error.Closed
try testing.expectEqual(@as(u32, 10), try q.getOne(io));
try testing.expectEqual(@as(u32, 20), try q.getOne(io));
try testing.expectError(error.Closed, q.getOne(io));
```

还有对应的 `put` / `putAll` / `get` 批量方法，以及不引入取消点的 `*Uncancelable` 变体。

## 5. 取消保护与显式取消点

写清理逻辑或必须成对完成的临界区时，不希望中途突然被 `error.Canceled` 打断，可以用 `io.swapCancelProtection(.blocked)` 临时屏蔽取消；反过来，CPU 密集的长循环里没有 I/O 调用，可以主动插入 `try io.checkCancel()` 响应外部取消：

```zig
const prev = io.swapCancelProtection(.blocked);
defer _ = io.swapCancelProtection(prev);

// 临界区内的 Io 操作不会返回 error.Canceled

// 长循环中手动插入取消点（未取消时直接返回 void）
try io.checkCancel();
```

## 6. 高频踩坑预警

1. **忘了配 `defer cancel`**：`io.async` / `Io.Group` / `Io.Select` 只要函数可能提前 `return`，就必须挂上 `defer cancel`（或 `cancelDiscard`）。
2. **把 `error.Canceled` 当业务关闭吞掉**：取消和 `error.Closed` 语义不同；消费者/生产者遇到取消要及时清理或唤醒对端，别静默卡死另一侧。
3. **假设 `io.async` 一定新开线程**：如果两个任务靠彼此发信号才能继续，用 `io.async` 可能死锁在单线程同步执行上——这种情况必须用 `io.concurrent` 并处理 `error.ConcurrencyUnavailable`。
4. **取消保护忘记恢复**：`swapCancelProtection(.blocked)` 后一定立刻 `defer _ = io.swapCancelProtection(prev)`，别把整条调用链的取消能力永久关掉。
