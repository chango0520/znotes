---
title: "并发实战：线程、锁、条件变量与线程池"
description: "从 std.Thread 到 Io.Mutex/Condition，再到可复用的固定线程池；把并发原语和真实任务调度串起来。"
---

## 1. 先看清并发工具箱

Zig 从 0.16 起把可能阻塞的操作统一收进了 `std.Io`，**同步原语也跟着搬了家**：现在用的是 `Io.Mutex`、`Io.Condition`、`Io.Semaphore`、`Io.RwLock`，不再从 `std.Thread` 下面找 `Mutex`。并且它们的 `lock` / `wait` / `unlock` 都需要显式传入 `io`：

| 需求 | 推荐 API | 关键点 |
|---|---|---|
| 创建线程 | `std.Thread.spawn` | 返回 `Thread`，必须 `join()` 或 `detach()` |
| 无锁计数/标志 | `std.atomic.Value(T)` | `load` / `store` / `fetchAdd` / `cmpxchgWeak` / `cmpxchgStrong` 都带内存序 |
| 互斥临界区 | `Io.Mutex` | `lock(io)` 可取消，`lockUncancelable(io)` 不引入取消点 |
| 等待条件成立 | `Io.Condition` | 必须配合 `Io.Mutex`，并且放在 `while` 循环里等待 |
| 限制并发数量 | `Io.Semaphore` | `wait(io)` / `post(io)` |
| 读写锁 | `Io.RwLock` | `lock` / `unlock` 与 `lockShared` / `unlockShared` |

记住一个现实：`spawn` 其实也接受返回 `!void` 的线程函数，但 **`join()` 拿不到那个错误**——它会被直接丢掉。所以惯例仍是线程函数返回 `void`、不能随便 `try`：在 worker 里用 `lockUncancelable` / `waitUncancelable`，真有错误就写进共享状态/日志，由主线程 `join` 后统一检查（显式错误通道）。

## 2. 创建线程与原子计数

先不共享复杂数据，只用原子变量验证“4 个线程各自加 1000 次”。注意线程函数拿的是指向共享结构的指针，不能传临时变量地址：

```zig
const std = @import("std");

test "threads increment atomic counter" {
    const Counter = struct {
        value: std.atomic.Value(usize) = .init(0),

        fn run(self: *@This()) void {
            for (0..1000) |_| {
                _ = self.value.fetchAdd(1, .monotonic);
            }
        }
    };

    var counter: Counter = .{};
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| {
        t.* = try std.Thread.spawn(.{}, Counter.run, .{&counter});
    }
    for (threads) |t| t.join();

    try std.testing.expectEqual(@as(usize, 4000), counter.value.load(.seq_cst));
}
```

几个容易忽略的点：

- `monotonic` 足够用于单纯计数；如果原子变量还负责发布其他内存写入，就要用 `acquire` / `release` 配对。
- `spawn` 之后一定要 **`join()`** 等待线程结束并回收资源；只有确定不需要等待时才 `detach()`。
- 线程函数参数里不要传局部变量的裸指针，除非你保证该变量在所有线程 `join` 前一直存活。

## 3. 用 Io.Mutex 保护临界区

原子变量适合简单计数，多字段共享状态还是得靠互斥锁。`Io.Mutex.lock(io)` 返回 `Io.Cancelable!void`，所以在普通可返回错误的函数里可以 `try`；在线程入口这种 `void` 函数里，直接用 `lockUncancelable(io)` 更省事：

```zig
const std = @import("std");
const Io = std.Io;

const Shared = struct {
    mutex: Io.Mutex = .init,
    value: usize = 0,

    fn bump(self: *@This(), io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.value += 1;
    }
};

const Worker = struct {
    shared: *Shared,
    io: Io,

    fn run(w: *@This()) void {
        for (0..1000) |_| w.shared.bump(w.io);
    }
};

test "mutex protects shared counter" {
    const io = std.testing.io;
    var shared: Shared = .{};
    var contexts = [_]Worker{
        .{ .shared = &shared, .io = io },
        .{ .shared = &shared, .io = io },
        .{ .shared = &shared, .io = io },
        .{ .shared = &shared, .io = io },
    };
    var threads: [contexts.len]std.Thread = undefined;
    for (&threads, &contexts) |*t, *ctx| {
        t.* = try std.Thread.spawn(.{}, Worker.run, .{ctx});
    }
    for (threads) |t| t.join();

    try std.testing.expectEqual(@as(usize, 4000), shared.value);
}
```

> `defer self.mutex.unlock(io);` 一定要紧跟在成功加锁之后，它的价值是防**提前 `return` 和错误传播**时漏解锁。注意 panic 不是异常展开：panic / `std.process.exit()` 时 defer **不保证执行**，锁照样带走——但那时进程已经在终止了，真正要防的是正常路径上的漏解锁。

## 4. 条件变量：等待“队列非空”

`Io.Condition` 的典型用法是生产者/消费者：

1. 先锁住互斥量；
2. 用 `while (条件不满足)` 包住 `cond.wait(io, &mutex)`，醒来后重新检查条件；
3. 修改共享状态后调用 `signal(io)` 唤醒一个等待者，或 `broadcast(io)` 唤醒全部；
4. 最后解锁。

**为什么必须用 `while` 而不是 `if`？** 条件变量可能发生虚假唤醒，而且醒来后条件也可能被别的线程改掉。下面这个线程池就是标准范式。

## 5. 固定线程池：把 Task 丢进队列

有了线程、锁和条件变量，就可以把“每个请求开一个线程”升级成固定大小线程池。核心结构是：任务队列 + `closed` 标志 + 若干 worker。`deinit()` 会设置关闭标志、广播唤醒所有 worker，并等待它们把队列里剩余任务跑完再回收。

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

注意这里把 `pool` 放在局部作用域里，靠 `defer pool.deinit()` 在作用域结束时**先排空队列、再 `join` 所有 worker**，然后才能断言 `counter == 100`。这也是测试并发代码的一个小技巧：用作用域强制同步点。

**生命周期契约（这个实现没写在签名里，误用不会报错、只会出事）：**

- `deinit()` **只能调用一次**，之后不能再 `submit` / `start`；`submit` 与 `deinit` 并发调用也不合法，要先停掉所有生产者再 `deinit`。
- **没 `start` 就 `deinit`**：队列里已提交的任务会被静默丢弃，`ctx` 的所有权没人回收——先 `start` 再 `submit`，或自己负责清理没跑的任务。
- `start` 中途失败（spawn 不出第 N 个线程）会把池子置为 `closed` 并 join 已起的 worker，**不可重试**，队列里任务同样被丢弃；想要可重试得自己改实现。
- 队列是**无界**的，且出队用 `orderedRemove(0)` 是 O(n)：生产快于消费时内存无上限、队列越长出队越慢。需要背压就换 [数据结构篇](/stdlib/data-structures/) 的有界 `TaskQueue`（满时阻塞或拒绝）。
- task 里 panic 会**带崩整个进程**（panic 不展开、没有捕获机制）；task 也没有错误/结果通道，结果要自己写回 `ctx`；worker 里再 `submit` 子任务并同步等它完成，可能把所有 worker 堵死（池内死锁）。

## 6. 踩坑预警

1. **`ThreadPool` 启动后不能随便移动**：worker 持有的是 `*ThreadPool` 指针，`start()` 之后就把池子固定在原地址，别拷贝结构体。
2. **条件等待一定套 `while`**：`if` 被虚假唤醒一次就会读到不完整状态。
3. **锁里的操作尽量短**：不要在持有 `Io.Mutex` 时做文件 I/O、格式化输出或等待另一个线程，否则容易把并发变成串行。
4. **`Io.Mutex.lock` 会返回错误**：在 `void` 线程入口用 `lockUncancelable`；在 `!void` 函数里再 `try`。
5. **`detach()` 后不能再操作 `Thread`**：不等待就 detach；要等结果就 join，二者只能选一个。
6. **测试里用 `std.testing.io`**：它已经初始化好一套线程化 `Io`，不要自己手搓假的 `Io` 值。
7. **共享分配器要选线程安全的**：`init.gpa` 和进程级 `init.arena` 文档标注为线程安全，可以跨线程共享；但自己建的 `ArenaAllocator` 默认不是，每线程一份或自己加锁。`init.environ_map` 也不是线程安全的，别并发读写。
