---
title: "并发实战：线程、原子、互斥与条件变量"
description: "掌握 std.Thread、std.atomic.Value、Io.Mutex 与 Io.Condition；固定线程池已独立为 concurrency/thread-pool。"
---

> 本篇的「固定线程池」章节已拆分为独立专题：**[固定线程池：Task 抽象、退出路径与生命周期契约](/concurrency/thread-pool/)**；原链接与 `#thread-pool` 锚点保持可用。

## 1. 先看清并发工具箱

能交给运行时调度时，**优先使用 [std.Io 结构化并发与取消模型](/advanced/std-io-concurrency/)**（`io.async`、`Io.Group`、`Io.Select`、`Io.Queue`）。需要直接操作线程和底层同步原语时，再使用下表：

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

**为什么必须用 `while` 而不是 `if`？** 条件变量可能发生虚假唤醒，而且醒来后条件也可能被别的线程改掉。完整示例见 **[线程安全有界任务队列](/concurrency/bounded-queue/)** 与 **[固定线程池](/concurrency/thread-pool/)**。

## 5. 固定线程池：把 Task 丢进队列

固定线程池的完整实现（`Task`、`taskFrom`、`ThreadPool`）、测试与生命周期契约已独立成篇：

- 前往阅读：**[固定线程池：Task 抽象、退出路径与生命周期契约](/concurrency/thread-pool/)**
- 需要背压的有界队列见：**[线程安全有界任务队列](/concurrency/bounded-queue/)**

## 6. 踩坑预警

1. **条件等待一定套 `while`**：`if` 被虚假唤醒一次就会读到不完整状态。
2. **锁里的操作尽量短**：不要在持有 `Io.Mutex` 时做文件 I/O、格式化输出或等待另一个线程，否则容易把并发变成串行。
3. **`Io.Mutex.lock` 会返回错误**：在 `void` 线程入口用 `lockUncancelable`；在 `!void` 函数里再 `try`。
4. **`detach()` 后不能再操作 `Thread`**：不等待就 detach；要等结果就 join，二者只能选一个。
5. **测试里用 `std.testing.io`**：它已经初始化好一套线程化 `Io`，不要自己手搓假的 `Io` 值。
6. **共享分配器要选线程安全的**：`init.gpa` 和进程级 `init.arena` 文档标注为线程安全，可以跨线程共享；但自己建的 `ArenaAllocator` 默认不是，每线程一份或自己加锁。`init.environ_map` 也不是线程安全的，别并发读写。详见 [分配器实战](/stdlib/allocators/)。
7. **线程池相关陷阱**：`start()` 后不可移动、不可重复 `deinit`、池内禁止同步等子任务等契约见 **[固定线程池](/concurrency/thread-pool/)**。
