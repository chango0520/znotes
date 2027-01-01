---
title: "固定线程池：Task 抽象、退出路径与生命周期契约"
description: "基于 std.Thread、Io.Mutex 和 Io.Condition 的固定线程池实现、任务适配器、优雅排空测试与生命周期契约。"
---

如果任务可以交给运行时调度，**优先考虑 [std.Io 结构化并发与取消模型](/advanced/std-io-concurrency/) 里的 `Io.Group` 和 `Io.Queue`**，它们自带取消传播与作用域收尾，不需要手写锁和退出标志。当你需要固定 OS 线程数、控制阻塞任务池或理解线程池底层原理时，再手写下面这套实现。前置原语见 [并发原语：线程、原子、互斥与条件变量](/stdlib/concurrency/)。

## 1. 核心实现：Task 适配器 + 固定 worker

核心结构是：任务队列 + `closed` 标志 + 若干 worker。`deinit()` 会设置关闭标志、广播唤醒所有 worker，并等待它们把队列里剩余任务跑完再回收。

```zig
const std = @import("std");
const Io = std.Io;

/// 一个任务 = 函数指针 + 上下文指针（类型擦除，见 anyopaque）。
/// 池子不关心任务具体做什么，只管调用 run(ctx)。
pub const Task = struct {
    run: *const fn (ctx: *anyopaque) void,
    ctx: *anyopaque,
};

/// 把「fn (*T) void + *T」适配成 Task，省去手写 @ptrCast。
/// 调用方须保证 ctx 在 deinit() join 所有工作线程前一直存活。
pub fn taskFrom(comptime T: type, comptime function: fn (*T) void, ctx: *T) Task {
    const Adapter = struct {
        fn run(ptr: *anyopaque) void {
            const typed: *T = @ptrCast(@alignCast(ptr)); // 转回真实类型
            function(typed);
        }
    };
    return .{ .run = Adapter.run, .ctx = ctx };
}

/// 固定大小线程池：count 个工人 + 一个任务队列。
/// 用法：init → start(n) → submit(...) 若干次 → deinit。
pub const ThreadPool = struct {
    io: Io,
    allocator: std.mem.Allocator,
    mutex: Io.Mutex = .init, // 保护 queue 和 closed
    cond: Io.Condition = .init, // 没活时工人睡在这，有活时被唤醒
    queue: std.ArrayList(Task) = .empty, // 待办清单（无界，见下方契约）
    workers: std.ArrayList(std.Thread) = .empty, // 工人线程句柄，deinit 时 join
    closed: bool = false, // 关门标志：不再收新任务，工人排空后退出

    pub fn init(io: Io, allocator: std.mem.Allocator) ThreadPool {
        return .{ .io = io, .allocator = allocator };
    }

    /// 启动 count 个工人。只能调一次，失败后池子不可复用。
    pub fn start(pool: *ThreadPool, count: usize) !void {
        if (count == 0) return error.InvalidWorkerCount;
        if (pool.workers.items.len != 0 or pool.closed) return error.InvalidState;
        // 先预留容量：后面登记线程就不会失败，没有「启动了却没登记」的窗口
        try pool.workers.ensureTotalCapacity(pool.allocator, count);

        // 中途 spawn 失败时回滚：叫醒已启动的工人、join 回收，不留野线程
        errdefer {
            pool.mutex.lockUncancelable(pool.io);
            pool.closed = true;
            pool.cond.broadcast(pool.io);
            pool.mutex.unlock(pool.io);
            for (pool.workers.items) |t| t.join();
            pool.workers.clearRetainingCapacity();
        }

        for (0..count) |_| {
            const t = try std.Thread.spawn(.{}, workerMain, .{pool});
            pool.workers.appendAssumeCapacity(t); // 预留过，保证不失败
        }
    }

    /// 把任务扔进队列并唤醒一个工人。关门后提交报错。
    pub fn submit(pool: *ThreadPool, task: Task) !void {
        try pool.mutex.lock(pool.io);
        defer pool.mutex.unlock(pool.io);

        if (pool.closed) return error.PoolClosed;
        try pool.queue.append(pool.allocator, task);
        pool.cond.signal(pool.io); // 只唤醒一个就够：一个任务只需一个工人
    }

    /// 关门：拒绝新任务，唤醒所有工人，等它们排空队列后回收。
    /// 只能调一次；没 start 就 deinit 的话，队列里的任务会被静默丢弃。
    pub fn deinit(pool: *ThreadPool) void {
        // 必须在持锁下设 closed 并广播，防止丢失唤醒
        pool.mutex.lockUncancelable(pool.io);
        pool.closed = true;
        pool.cond.broadcast(pool.io); // 广播：所有睡着的工人都得醒来检查
        pool.mutex.unlock(pool.io);

        for (pool.workers.items) |t| t.join(); // 等工人全部退出
        pool.workers.deinit(pool.allocator);
        pool.queue.deinit(pool.allocator);
    }

    /// 工人主循环：取任务 → 执行 → 重复；没活就睡，关门且排空就退出。
    fn workerMain(pool: *ThreadPool) void {
        while (true) {
            pool.mutex.lockUncancelable(pool.io);
            // while 不是 if：被唤醒不代表有活（伪唤醒/被别人抢走），要复查
            while (pool.queue.items.len == 0 and !pool.closed) {
                pool.cond.waitUncancelable(pool.io, &pool.mutex); // 睡时自动放锁
            }
            if (pool.queue.items.len == 0 and pool.closed) {
                pool.mutex.unlock(pool.io);
                return; // 关门且没活了，下班
            }
            const task = pool.queue.orderedRemove(0); // 取队首（O(n)，见契约）
            pool.mutex.unlock(pool.io); // 执行前放锁：别让一个任务堵住整个池子
            task.run(task.ctx);
        }
    }
};
```

> `Task` 的类型擦除原理见 [语法速查：`*anyopaque`](/syntax/#anyopaque)。

## 2. 使用与测试

用起来就是构造 → `start(n)` → 反复 `submit()` → 结束析构：

```zig
const std = @import("std");

test "thread pool runs all tasks" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const Counter = struct {
        counter: *std.atomic.Value(usize),

        fn run(self: *@This()) void {
            _ = self.counter.fetchAdd(1, .monotonic);
        }
    };

    var counter: std.atomic.Value(usize) = .init(0);
    {
        var pool: ThreadPool = .init(io, gpa);
        defer pool.deinit();
        try pool.start(4);

        var tasks: [100]Counter = undefined;
        for (&tasks) |*t| {
            t.* = .{ .counter = &counter };
            try pool.submit(taskFrom(Counter, Counter.run, t));
        }
    }

    try std.testing.expectEqual(@as(usize, 100), counter.load(.seq_cst));
}
```

把 `pool` 放在局部作用域里，靠 `defer pool.deinit()` 在作用域结束时**先排空队列、再 `join` 所有 worker**，然后才能断言 `counter == 100`。

## 3. 生命周期契约与错误回传

以下契约没有写在函数签名里，误用不会编译报错、但会在运行期出问题：

- `deinit()` **只能调用一次**，之后不能再 `submit` / `start`；`submit` 与 `deinit` 并发调用也不合法，要先停掉所有生产者再 `deinit`。
- **没 `start` 就 `deinit`**：队列里已提交的任务会被静默丢弃，`ctx` 的所有权没人回收——先 `start` 再 `submit`，或自己负责清理没跑的任务。
- `start` 中途失败（spawn 不出第 N 个线程）会把池子置为 `closed` 并 join 已起的 worker，**不可重试**，队列里任务同样被丢弃。
- **`ThreadPool` 启动后不能移动**：worker 持有的是 `*ThreadPool` 指针，`start()` 之后固定在原地址。
- 队列是**无界**的，且出队用 `orderedRemove(0)` 是 O(n)：生产快于消费时内存无上限、队列越长出队越慢。需要背压就换 [线程安全有界任务队列](/concurrency/bounded-queue/)。
- **错误与结果回传**：task 里 panic 会带崩整个进程；task 函数返回 `void` 没有内置错误通道，需要把结果或错误写回 `ctx`，在 `deinit()` join 完成后由调用方统一检查。
- **避免池内死锁**：不要在 worker 里再 `submit` 子任务并同步等它完成，否则可能把所有 worker 堵死。
