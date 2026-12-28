//! 对应文章: content/stdlib/data-structures.smd
//! 由文章中的 zig 代码块按顺序组装: 补齐默认上下文 (std/Io/path), 去除重复 import。
//! 文章全部代码块均为完整可组装片段, 无跳过内容。

const std = @import("std");
const Io = std.Io;

pub fn LruCache(comptime K: type, comptime V: type) type {
    return struct {
        const Self = @This();
        const Node = struct {
            key: K,
            value: V,
            prev: ?*Node = null,
            next: ?*Node = null,
        };

        allocator: std.mem.Allocator,
        map: std.AutoHashMap(K, *Node),
        capacity: usize,
        head: ?*Node = null,
        tail: ?*Node = null,

        pub const InitError = error{InvalidCapacity};

        pub fn init(allocator: std.mem.Allocator, capacity: usize) InitError!Self {
            if (capacity == 0) return error.InvalidCapacity;
            return .{
                .allocator = allocator,
                .map = std.AutoHashMap(K, *Node).init(allocator),
                .capacity = capacity,
            };
        }

        pub fn deinit(self: *Self) void {
            var node = self.head;
            while (node) |n| {
                const next = n.next;
                self.allocator.destroy(n);
                node = next;
            }
            self.map.deinit();
            self.* = undefined;
        }

        pub fn count(self: *const Self) usize {
            return self.map.count();
        }

        pub fn get(self: *Self, key: K) ?V {
            const node = self.map.get(key) orelse return null;
            self.moveToFront(node);
            return node.value;
        }

        pub fn put(self: *Self, key: K, value: V) !void {
            if (self.map.get(key)) |node| {
                node.value = value;
                self.moveToFront(node);
                return;
            }

            // 先分配新节点并预留 map 槽位，避免后续 OOM 导致旧缓存被白白淘汰
            const node = try self.allocator.create(Node);
            errdefer self.allocator.destroy(node);
            try self.map.ensureUnusedCapacity(1);

            if (self.map.count() == self.capacity) {
                if (self.tail) |old| {
                    self.detach(old);
                    _ = self.map.remove(old.key); // 须在 destroy 前移除，防止 map key 悬垂
                    self.allocator.destroy(old);
                }
            }

            node.* = .{ .key = key, .value = value };
            self.map.putAssumeCapacity(key, node); // 前面已 ensureUnusedCapacity(1)
            self.pushFront(node);
        }

        pub fn remove(self: *Self, key: K) bool {
            const node = self.map.get(key) orelse return false;
            self.detach(node);
            _ = self.map.remove(key);
            self.allocator.destroy(node);
            return true;
        }

        fn pushFront(self: *Self, node: *Node) void {
            node.prev = null;
            node.next = self.head;
            if (self.head) |old_head| old_head.prev = node;
            self.head = node;
            if (self.tail == null) self.tail = node; // 空表插入时 head/tail 指向同一节点
        }

        fn detach(self: *Self, node: *Node) void {
            if (node.prev) |prev| {
                prev.next = node.next;
            } else {
                self.head = node.next; // 摘的是头节点
            }
            if (node.next) |next| {
                next.prev = node.prev;
            } else {
                self.tail = node.prev; // 摘的是尾节点
            }
            node.prev = null;
            node.next = null;
        }

        fn moveToFront(self: *Self, node: *Node) void {
            if (self.head == node) return;
            self.detach(node);
            self.pushFront(node);
        }
    };
}

test "LRU eviction and refresh order" {
    const gpa = std.testing.allocator;
    var cache = try LruCache(u32, []const u8).init(gpa, 2);
    defer cache.deinit();

    try cache.put(1, "one");
    try cache.put(2, "two");
    try std.testing.expectEqualStrings("one", cache.get(1).?); // 1 重新变成 MRU
    try cache.put(3, "three"); // 淘汰最久没用的 2

    try std.testing.expectEqual(@as(?[]const u8, null), cache.get(2));
    try std.testing.expectEqualStrings("three", cache.get(3).?);
    try std.testing.expectEqualStrings("one", cache.get(1).?);
    try std.testing.expectEqual(@as(usize, 2), cache.count());

    try cache.put(1, "ONE"); // 更新已有 key 不增加数量
    try std.testing.expectEqualStrings("ONE", cache.get(1).?);
    try std.testing.expectEqual(@as(usize, 2), cache.count());
    try std.testing.expect(cache.remove(1));
    try std.testing.expect(!cache.remove(1));
    try std.testing.expectEqual(@as(usize, 1), cache.count());
}

test "LRU rejects zero capacity" {
    try std.testing.expectError(error.InvalidCapacity, LruCache(u32, u32).init(std.testing.allocator, 0));
}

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
