---
title: "线程安全有界任务队列"
description: "基于 Io.Mutex 与 Io.Condition 的固定容量环形缓冲区，验证满/空等待、关闭排空与取消语义。"
---

把 [并发原语](/stdlib/concurrency/) 的 `Io.Mutex` / `Io.Condition` 落成一个可复用的有界环形缓冲区：生产者满了能等、消费者空了能等、关闭后能把剩余元素排空。如果业务可以直接用结构化并发，优先看 [std.Io 结构化并发与取消模型](/advanced/std-io-concurrency/) 里的 `Io.Queue`；本篇展示底层手写实现与边界语义。

## 1. 环形缓冲区与同步设计

用固定容量环形缓冲区 `buf: [cap]T`，配合一把互斥锁和两个条件变量：

- `not_empty`：消费者在队列为空时等待；`push` 后 `signal`；
- `not_full`：生产者在队列满时等待；`pop` 后 `signal`；
- `closed`：关闭后 `broadcast` 唤醒两边；消费者把剩余元素取完后返回 `error.QueueClosed`。

```zig
const std = @import("std");
const Io = std.Io;

pub fn TaskQueue(comptime T: type, comptime cap: usize) type {
    if (cap == 0) @compileError("TaskQueue capacity must be > 0");

    return struct {
        const Self = @This();

        io: Io,
        mutex: Io.Mutex = .init,
        not_empty: Io.Condition = .init,
        not_full: Io.Condition = .init,
        buf: [cap]T = undefined,
        head: usize = 0,
        tail: usize = 0,
        len: usize = 0,
        closed: bool = false,

        pub const QueueError = error{QueueClosed} || Io.Cancelable;

        pub fn init(io: Io) Self {
            return .{ .io = io };
        }

        pub fn push(q: *Self, item: T) QueueError!void {
            try q.mutex.lock(q.io);
            defer q.mutex.unlock(q.io);

            // while 防虚假唤醒，同时在 close 后立刻退出等待
            while (q.len == cap and !q.closed) {
                try q.not_full.wait(q.io, &q.mutex);
            }
            if (q.closed) return error.QueueClosed;

            q.buf[q.tail] = item;
            q.tail = (q.tail + 1) % cap; // cap > 0 已在编译期检查
            q.len += 1;
            q.not_empty.signal(q.io);
        }

        pub fn pop(q: *Self) QueueError!T {
            try q.mutex.lock(q.io);
            defer q.mutex.unlock(q.io);

            while (q.len == 0 and !q.closed) {
                try q.not_empty.wait(q.io, &q.mutex);
            }
            // 关闭后允许消费者先排空剩余元素，只有彻底空了才返回 QueueClosed
            if (q.len == 0 and q.closed) return error.QueueClosed;

            const item = q.buf[q.head];
            q.head = (q.head + 1) % cap;
            q.len -= 1;
            q.not_full.signal(q.io);
            return item;
        }

        pub fn close(q: *Self) void {
            // 在锁内修改 closed 并广播两个条件变量，避免丢失唤醒
            q.mutex.lockUncancelable(q.io);
            q.closed = true;
            q.not_empty.broadcast(q.io);
            q.not_full.broadcast(q.io);
            q.mutex.unlock(q.io);
        }
    };
}
```

## 2. 生产者消费者测试

生产者往容量 4 的队列里塞 1..100，塞完关闭队列；消费者不断 `pop` 累加，直到 `pop` 返回 `QueueClosed`。最后断言总和等于 `5050`：

```zig
const std = @import("std");

test "TaskQueue producer consumer" {
    const io = std.testing.io;
    const Queue = TaskQueue(u32, 4);

    const Context = struct {
        queue: *Queue,
        sum: *std.atomic.Value(u64),

        fn produce(ctx: *@This()) void {
            // 无论正常塞完、被关闭还是被取消，退出前都 close，
            // 否则消费者可能永久等在 not_empty 上。
            defer ctx.queue.close();
            for (1..101) |i| {
                ctx.queue.push(@intCast(i)) catch |err| switch (err) {
                    error.QueueClosed, error.Canceled => return,
                };
            }
        }

        fn consume(ctx: *@This()) void {
            while (true) {
                const value = ctx.queue.pop() catch |err| switch (err) {
                    // 正常排空结束
                    error.QueueClosed => return,
                    // 消费者被取消：close 唤醒可能堵在 not_full 的生产者，
                    // 否则它会永久等待。别把 Canceled 和 QueueClosed 混为一谈。
                    error.Canceled => {
                        ctx.queue.close();
                        return;
                    },
                };
                _ = ctx.sum.fetchAdd(value, .monotonic);
            }
        }
    };

    var queue: Queue = .init(io);
    var sum: std.atomic.Value(u64) = .init(0);
    var ctx: Context = .{ .queue = &queue, .sum = &sum };

    const producer = try std.Thread.spawn(.{}, Context.produce, .{&ctx});
    const consumer = try std.Thread.spawn(.{}, Context.consume, .{&ctx});
    producer.join();
    consumer.join();

    try std.testing.expectEqual(@as(u64, 5050), sum.load(.seq_cst));
}
```

这个队列可以替换 [固定线程池](/concurrency/thread-pool/) 里的 `std.ArrayList(Task) + orderedRemove(0)`（把出队从 O(n) 降到 O(1)，并在队列满时通过 `submit` 阻塞背压）；注意 `TaskQueue.pop` 返回 `QueueError!T`（含 `Io.Cancelable`），接进返回 `void` 的 `workerMain` 时需要显式处理取消/错误，或补充一个 `popUncancelable` 版本。

> ⚠️ **取消不是关闭。** `push` / `pop` 都可能返回 `error.Canceled`，如果像 `catch return` 那样和 `QueueClosed` 一起吞掉直接退出：生产者被取消又没 `close`，消费者会永久等在 `not_empty`；消费者被取消，生产者会在队列满时永久等在 `not_full`。上面测试的写法是范式：生产者 `defer close()`，消费者区分两种错误、被取消时主动 `close()` 唤醒对方。
>
> **元素所有权**：队列只存 T 的拷贝，不清理元素。`close` 后没被取走的剩余元素、以及槽位里残留的旧拷贝，都归调用方负责——T 是拥有型（切片/句柄）时，要么保证排空，要么自己遍历清理，别指望队列帮你 free。

## 3. 踩坑预警

1. **条件变量等待不加 `while`**：虚假唤醒和竞争都会让逻辑读到错误状态。
2. **关闭队列后直接丢弃剩余元素**：如果希望优雅排空，`closed` 后消费者应继续取完；只有当 `len == 0 and closed` 才返回 `QueueClosed`。
3. **容量为 0**：`TaskQueue` 在编译期用 `@compileError` 拒绝，避免环形缓冲区出现 `% 0`。
4. **队列不清理元素**：拥有型类型（堆切片、句柄）放进去前先想清楚谁 free。
5. **把 `error.Canceled` 当 `error.QueueClosed` 吞掉**：一方被取消直接退出、又不 `close`，另一方会永久阻塞。

## 延伸阅读

- [数据结构实战概览](/stdlib/data-structures/)：原合集入口与旧章节索引。
- [LRU Cache](/memory/lru-cache/)：另一篇从数据结构实战拆出的缓存淘汰专题。
- [固定线程池](/concurrency/thread-pool/)：配合有界队列给工作线程加背压。
