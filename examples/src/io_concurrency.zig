//! 对应文章: content/advanced/std-io-concurrency.smd
//! 覆盖: io.async / future.cancel / future.await、io.concurrent、
//!       Io.Group 批量任务组、Io.Select 竞速选择、Io.Queue 有界队列、
//!       io.swapCancelProtection / io.checkCancel 取消保护与取消点。
//! 验证: zig test examples/src/io_concurrency.zig

const std = @import("std");
const Io = std.Io;
const testing = std.testing;

fn computeSquare(x: u32) u32 {
    return x * x;
}

fn slowWork(io: Io, delay_ms: u64, value: u32) !u32 {
    try io.sleep(.fromMilliseconds(@intCast(delay_ms)), .awake);
    return value;
}

// ---------------------------------------------------------------------------
// 1. io.async: 最便携，可能并发也可能当前线程同步执行，配 defer cancel 兜底
// ---------------------------------------------------------------------------

test "io.async and await with defer cancel" {
    const io = testing.io;

    var fut = io.async(computeSquare, .{7});
    // 启动后务必兜底 cancel：若提前 return，不泄漏未完成的异步任务
    defer _ = fut.cancel(io);

    try testing.expectEqual(@as(u32, 49), fut.await(io));
}

// ---------------------------------------------------------------------------
// 2. Io.Group: 管理一批无返回值任务，统一 await 或 cancel
// ---------------------------------------------------------------------------

test "Io.Group runs batch tasks and waits for all" {
    const io = testing.io;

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

    try group.await(io);
    try testing.expectEqual(@as(u32, 15), sum.load(.monotonic));
}

// ---------------------------------------------------------------------------
// 3. Io.Select: 竞速选择，按完成顺序逐个取结果
// ---------------------------------------------------------------------------

test "Io.Select yields completed task results" {
    const io = testing.io;

    const Outcome = union(enum) {
        fast: Io.Cancelable!u32,
        slow: Io.Cancelable!u32,
    };

    var buf: [2]Outcome = undefined;
    var select: Io.Select(Outcome) = .init(io, &buf);
    defer select.cancelDiscard();

    select.async(.fast, slowWork, .{ io, 5, 11 });
    select.async(.slow, slowWork, .{ io, 40, 99 });

    // 先拿第一个完成的任务结果，剩下的交给 defer select.cancelDiscard() 清理
    const first = try select.await();
    switch (first) {
        .fast => |res| try testing.expectEqual(@as(u32, 11), try res),
        .slow => |res| try testing.expectEqual(@as(u32, 99), try res),
    }
}

// ---------------------------------------------------------------------------
// 4. Io.Queue(T): 标准库自带的有界线程安全 FIFO 队列
// ---------------------------------------------------------------------------

test "Io.Queue putOne getOne and close drain semantics" {
    const io = testing.io;

    var backing: [4]u32 = undefined;
    var q: Io.Queue(u32) = .init(&backing);

    try q.putOne(io, 10);
    try q.putOne(io, 20);
    q.close(io);

    // close 后已入队元素仍能按 FIFO 顺序排空，彻底空了才返回 error.Closed
    try testing.expectEqual(@as(u32, 10), try q.getOne(io));
    try testing.expectEqual(@as(u32, 20), try q.getOne(io));
    try testing.expectError(error.Closed, q.getOne(io));
}

// ---------------------------------------------------------------------------
// 5. 取消保护与显式取消点
// ---------------------------------------------------------------------------

test "swapCancelProtection restores previous state and checkCancel works" {
    const io = testing.io;

    const prev = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(prev);

    // 正常未取消状态下 checkCancel 返回 void
    try io.checkCancel();
}
