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

pub const Task = struct {
    run: *const fn (ctx: *anyopaque) void,
    ctx: *anyopaque,
};

pub fn taskFrom(comptime T: type, comptime function: fn (*T) void, ctx: *T) Task {
    const Adapter = struct {
        fn run(ptr: *anyopaque) void {
            const typed: *T = @ptrCast(@alignCast(ptr));
            function(typed);
        }
    };
    return .{ .run = Adapter.run, .ctx = ctx };
}

pub const ThreadPool = struct {
    io: Io,
    allocator: std.mem.Allocator,
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    queue: std.ArrayList(Task) = .empty,
    workers: std.ArrayList(std.Thread) = .empty,
    closed: bool = false,

    pub fn init(io: Io, allocator: std.mem.Allocator) ThreadPool {
        return .{ .io = io, .allocator = allocator };
    }

    pub fn start(pool: *ThreadPool, count: usize) !void {
        if (count == 0) return error.InvalidWorkerCount;
        if (pool.workers.items.len != 0 or pool.closed) return error.InvalidState;
        try pool.workers.ensureTotalCapacity(pool.allocator, count);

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
            pool.workers.appendAssumeCapacity(t);
        }
    }

    pub fn submit(pool: *ThreadPool, task: Task) !void {
        try pool.mutex.lock(pool.io);
        defer pool.mutex.unlock(pool.io);

        if (pool.closed) return error.PoolClosed;
        try pool.queue.append(pool.allocator, task);
        pool.cond.signal(pool.io);
    }

    pub fn deinit(pool: *ThreadPool) void {
        pool.mutex.lockUncancelable(pool.io);
        pool.closed = true;
        pool.cond.broadcast(pool.io);
        pool.mutex.unlock(pool.io);

        for (pool.workers.items) |t| t.join();
        pool.workers.deinit(pool.allocator);
        pool.queue.deinit(pool.allocator);
    }

    fn workerMain(pool: *ThreadPool) void {
        while (true) {
            pool.mutex.lockUncancelable(pool.io);
            while (pool.queue.items.len == 0 and !pool.closed) {
                pool.cond.waitUncancelable(pool.io, &pool.mutex);
            }
            if (pool.queue.items.len == 0 and pool.closed) {
                pool.mutex.unlock(pool.io);
                return;
            }
            const task = pool.queue.orderedRemove(0);
            pool.mutex.unlock(pool.io);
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
