//! 对应文章: content/stdlib/concurrency.smd
//! 由文章中的 zig 代码块按顺序组装: 补齐默认上下文 (std/Io/path), 去除重复 import。
//! 文章全部代码块均为完整可组装片段, 无跳过内容。

const std = @import("std");
const Io = std.Io;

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
