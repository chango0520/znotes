---
title: "LRU Cache：HashMap + 双向链表"
description: "手写泛型 LruCache（AutoHashMap + 独立分配双向链表节点），讲清指针稳定性、所有权契约与命中刷新测试。"
---

把「哈希表的 O(1) 查找」和「双向链表的 O(1) 移动/删除」拼在一起，是缓存淘汰的经典解法。前置知识见 [常用集合容器](/stdlib/containers/)、[分配器实战](/stdlib/allocators/) 与 [comptime 与泛型](/advanced/comptime/)；同源于原 [数据结构实战概览](/stdlib/data-structures/)。

## 1. 核心不变式与实现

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

## 2. 测试：命中会刷新顺序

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

## 3. 踩坑预警

1. **map 存节点指针而不是节点副本**：链表操作需要稳定地址，节点单独 `create` 最省心；但 `deinit` 必须同时释放所有节点和 map。
2. **忘记处理更新已有 key**：`put` 命中已有 key 只更新值并移到头部，不能增加数量也不能再插一个节点。
3. **`AutoHashMap` 用切片 key 编译不过**：字符串 key 改用 `std.StringHashMap`，或自定义 hash/eql context。
4. **容量为 0**：`init` 返回 `error.InvalidCapacity`，在入口处挡掉非法配置。
5. **不清理 K/V**：拥有型类型（堆切片、句柄）放进去前先想清楚谁 free，`get` 返回的切片在淘汰后可能悬垂。

## 延伸阅读

- [线程安全有界任务队列](/concurrency/bounded-queue/)：另一种经典结构，练习 `Io.Mutex` 与 `Io.Condition`。
- [分配器实战](/stdlib/allocators/)：需要批量释放节点时，看看 Arena 怎么简化生命周期。
