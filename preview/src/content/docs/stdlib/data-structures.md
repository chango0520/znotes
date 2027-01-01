---
title: "数据结构实战：LRU Cache 与线程安全任务队列"
description: "手写泛型 LruCache（HashMap + 双向链表）和基于 Io.Mutex/Condition 的有界任务队列，并验证 O(1) 淘汰与生产者消费者。"
---

## 1. 为什么是这两个结构？

- **LRU Cache**：把「`HashMap` 的 O(1) 查找」和「双向链表的 O(1) 移动/删除」拼在一起，是缓存淘汰的经典解法；
- **线程安全任务队列**：把 [并发篇](/stdlib/concurrency/) 的 `Io.Mutex` / `Io.Condition` 落成一个可复用的有界环形缓冲区，生产者满了能等、消费者空了能等、关闭后能把剩余元素排空。

两者都不难，但能把容器操作、指针稳定性和条件变量套路一次性练熟。

## 2. LRU Cache：HashMap + 双向链表

核心不变式：

- 每个缓存项是一个单独 `create` 出来的 `Node`，`map` 只保存 `key -> *Node`；这样 `HashMap` 扩容重排时，节点地址不会变；
- 链表头 `head` 是 **最近使用（MRU）**，链表尾 `tail` 是 **最久未使用（LRU）**；
- `get` / `put` 命中后把节点移到头部；容量满时删掉 `tail`，再插入新节点。

```zig
const std = @import("std");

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
```

> `AutoHashMap` 不接受 `[]const u8` 切片 key（编译期会报错，因为切片哈希意图不明确）。字符串 key 请把 `map` 换成 `std.StringHashMap(*Node)`；整数/枚举/不含切片的 struct key 可以直接用这个泛型版本。

> ⚠️ **所有权契约：这个实现只适合 K/V 是值类型、或外部拥有且不可变的借用。** 它从不清理 K/V 本身：
>
> - `put` 更新已有 key 直接覆盖旧 value，旧 value 若是堆切片/句柄就**泄漏**；
> - 淘汰、`remove`、`deinit` 只 `destroy` 节点，不 free K/V；
> - `get` 返回 V 的拷贝，V 是切片时之后被淘汰/更新，调用方手里的切片就可能**悬垂**；
> - 字符串 key 的字节若被外部改动，哈希变了，map 内部就损坏（淘汰时 `map.remove(old.key)` 可能找不到条目，留下指向已释放节点的悬垂项）；自己 `dupe` 出来的 key，淘汰时谁 `free` 也没人管。
>
> 要支持拥有型 K/V，得加清理回调（或专门的 `deinit` 约定）在覆盖/淘汰/删除时释放旧值，并明确 key 由缓存 dupe 并负责 free。

## 3. LRU 测试：命中会刷新顺序

```zig
const std = @import("std");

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
```

这段测试故意让 `get(1)` 刷新顺序，再插入 3，确保被淘汰的是 2 而不是先插入的 1。

## 4. 线程安全有界任务队列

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

## 5. 生产者消费者测试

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

这个队列可以替换并发篇线程池里的 `std.ArrayList(Task) + orderedRemove(0)`（把出队从 O(n) 降到 O(1)，并在队列满时通过 `submit` 阻塞背压）；注意 `TaskQueue.pop` 返回 `QueueError!T`（含 `Io.Cancelable`），接进返回 `void` 的 `workerMain` 时需要显式处理取消/错误，或补充一个 `popUncancelable` 版本。

> ⚠️ **取消不是关闭。** `push` / `pop` 都可能返回 `error.Canceled`，如果像 `catch return` 那样和 `QueueClosed` 一起吞掉直接退出：生产者被取消又没 `close`，消费者会永久等在 `not_empty`；消费者被取消，生产者会在队列满时永久等在 `not_full`。上面测试的写法是范式：生产者 `defer close()`，消费者区分两种错误、被取消时主动 `close()` 唤醒对方。
>
> **元素所有权**：队列只存 T 的拷贝，不清理元素。`close` 后没被取走的剩余元素、以及槽位里残留的旧拷贝，都归调用方负责——T 是拥有型（切片/句柄）时，要么保证排空，要么自己遍历清理，别指望队列帮你 free。

## 6. 踩坑预警

1. **LRU 的 map 存节点指针而不是节点副本**：链表操作需要稳定地址，节点单独 `create` 最省心；但 `deinit` 必须同时释放所有节点和 map。
2. **忘记处理更新已有 key**：`put` 命中已有 key 只更新值并移到头部，不能增加数量也不能再插一个节点。
3. **`AutoHashMap` 用切片 key 编译不过**：字符串 key 改用 `std.StringHashMap`，或自定义 hash/eql context。
4. **条件变量等待不加 `while`**：虚假唤醒和竞争都会让逻辑读到错误状态。
5. **关闭队列后直接丢弃剩余元素**：如果希望优雅排空，`closed` 后消费者应继续取完；只有当 `len == 0 and closed` 才返回 `QueueClosed`。
6. **容量为 0**：LRU `init` 返回 `error.InvalidCapacity`，`TaskQueue` 在编译期用 `@compileError` 拒绝，别让环形缓冲区出现 `% 0`。
7. **LRU/队列不清理 K/V 与元素**：拥有型类型（堆切片、句柄）放进去前先想清楚谁 free，契约见第 2、5 节；`get` 返回的切片在淘汰后可能悬垂。
8. **把 `error.Canceled` 当 `error.QueueClosed` 吞掉**：一方被取消直接退出、又不 `close`，另一方会永久阻塞（见第 5 节）。
