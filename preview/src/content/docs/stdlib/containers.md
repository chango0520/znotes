---
title: "常用集合容器：ArrayList、HashMap 与 ArrayHashMap"
description: "掌握 Zig 非托管 ArrayList、StringHashMap / AutoHashMap 生命周期、保序 ArrayHashMap、自定义 Context 以及常用轻量集合选型。"
---

## 1. `ArrayList`：默认非托管写法

Zig 从 0.15 起默认把 `std.ArrayList(T)` 做成**非托管（unmanaged）**：结构体里不存 `allocator` 字段，既省一个指针大小，也避免每个容器都背着一份分配器。

```zig
const std = @import("std");

test "ArrayList unmanaged style" {
    const gpa = std.testing.allocator;

    var list: std.ArrayList(i32) = .empty;
    defer list.deinit(gpa); // 每次需要分配的操作都显式传 gpa

    try list.ensureTotalCapacity(gpa, 4); // 提前预留，避免反复扩容
    try list.append(gpa, 10);
    try list.appendSlice(gpa, &.{ 20, 30 });
    try std.testing.expectEqual(@as(usize, 3), list.items.len);
    try std.testing.expectEqual(@as(?i32, 30), list.last());
    try std.testing.expectEqual(@as(i32, 30), list.pop().?);

    // swapRemove 是 O(1)（会打乱顺序）；orderedRemove 是 O(n)（保持顺序）
    try std.testing.expectEqual(@as(i32, 10), list.swapRemove(0));
    list.clearRetainingCapacity(); // 清空长度但保留底层缓冲，适合循环复用
}
```

如果元素数量上限已知，也可以直接挂在栈数组上，完全零堆分配：

```zig
test "ArrayList fixed stack buffer" {
    var buf: [4]u8 = undefined;
    var list: std.ArrayList(u8) = .initBuffer(&buf);
    try list.appendBounded('z');
    try list.appendBounded('i');
    try list.appendBounded('g');
    try std.testing.expectEqualStrings("zig", list.items);
}
```

两条硬规矩：

- **扩容会让旧元素指针失效**：别在 `append` 之后继续拿着之前保存的 `&list.items[i]`。
- **每次必须传同一个 allocator**：结构体里不存分配器，编译器没法检查；中途换一个 `gpa` 扩容或 `deinit`，属于未定义行为。

## 2. `StringHashMap` 与 `AutoHashMap`：key 生命周期最容易踩坑

`std.StringHashMap` 和 `std.AutoHashMap` 都是托管版（内部保存 `allocator`）。用起来顺手，但记住核心约束：**`StringHashMap` 只存 key 的切片，不帮你拷贝字节！**

```zig
test "StringHashMap vs AutoHashMap" {
    const gpa = std.testing.allocator;

    // 若 key 来自临时缓冲或按行读取，必须先 dupe，且让 key 活得比 map 更久（LIFO 逆序释放）
    const key = try gpa.dupe(u8, "zig");
    defer gpa.free(key);

    var map: std.StringHashMap(u32) = .init(gpa);
    defer map.deinit();
    try map.put(key, 17);

    // “查不到就插入并修改”优先用 getOrPut，只做一次哈希
    const gop = try map.getOrPut("rust");
    if (!gop.found_existing) {
        gop.value_ptr.* = 0;
    }
    gop.value_ptr.* += 1;

    try std.testing.expectEqual(@as(?u32, 17), map.get("zig"));
    try std.testing.expectEqual(@as(?u32, 1), map.get("rust"));
}
```

key 来自临时缓冲区时，`getOrPut` 存进去的就是临时切片本身——必须在插入后立刻 `dupe` 并替换 `key_ptr`，失败还要回滚刚插入的条目：

```zig
const gop = try map.getOrPut(tmp_key);
if (!gop.found_existing) {
    gop.key_ptr.* = gpa.dupe(u8, tmp_key) catch |err| {
        _ = map.remove(tmp_key); // dupe 失败：回滚刚插入的条目
        return err;
    };
    gop.value_ptr.* = 0;
}
```

- key 是整数、枚举时用 `std.AutoHashMap(K, V)`；含浮点或切片字段的结构体不能直接自动哈希（编译器会直接报错，避免语义模糊）。
- `AutoHashMap([]const u8, V)` 会直接编译报错——字符串 key 用 `StringHashMap` 或自定义 Context。
- 迭代期间不要增删条目；触发扩容后之前拿到的 `key_ptr`/`value_ptr` 全部失效；`remove`/`deinit` 不会替你释放嵌套在 key/value 里的堆内存。

## 3. 保序哈希表：`std.array_hash_map`

旧教程里的托管版 `std.AutoArrayHashMap` / `std.StringArrayHashMap` 已在 0.16 移除，现在统一用非托管的 `std.array_hash_map.Auto(K, V)` 和 `std.array_hash_map.String(V)`。

和普通 `HashMap` 相比，它把所有 `keys` 和 `values` 连续存成数组，换来两个很实用的性质：**按插入顺序迭代**、**遍历热缓存友好**（可直接拿 `keys()` / `values()` 切片）：

```zig
test "array_hash_map preserves insertion order" {
    const gpa = std.testing.allocator;

    var map: std.array_hash_map.String(u32) = .empty;
    defer map.deinit(gpa);

    try map.put(gpa, "first", 1);
    try map.put(gpa, "second", 2);
    try map.put(gpa, "third", 3);

    try std.testing.expectEqual(@as(?u32, 2), map.get("second"));
    try std.testing.expectEqualStrings("first", map.keys()[0]);
    try std.testing.expectEqual(@as(u32, 3), map.values()[2]);
}
```

## 4. 自定义 HashMap Context

当你需要“忽略大小写的字符串 key”或“只按某几个字段比较的结构体 key”时，写一个只含 `hash` 和 `eql` 的 Context 结构体：

```zig
const CaseInsensitiveContext = struct {
    pub fn hash(_: @This(), key: []const u8) u64 {
        var h = std.hash.Wyhash.init(0);
        for (key) |ch| {
            const lower = std.ascii.toLower(ch);
            h.update(&.{lower});
        }
        return h.final();
    }

    pub fn eql(_: @This(), a: []const u8, b: []const u8) bool {
        return std.ascii.eqlIgnoreCase(a, b);
    }
};

test "custom case-insensitive HashMap context" {
    const gpa = std.testing.allocator;
    var map: std.HashMap([]const u8, u32, CaseInsensitiveContext, std.hash_map.default_max_load_percentage) = .init(gpa);
    defer map.deinit();

    try map.put("Content-Type", 1);
    try std.testing.expectEqual(@as(?u32, 1), map.get("content-type"));
}
```

## 5. 其他常用轻量集合速览

写业务前先扫一眼这张表，很多时候不用自己手搓数据结构：

| 需求 | 标准库类型 | 关键特点 |
| --- | --- | --- |
| 编译期固定的字符串映射表 | `std.StaticStringMap(V)` | 零堆分配，适合关键字/命令分发 |
| 以密集枚举为键的数组映射 | `std.EnumMap(E, V)` / `std.EnumSet(E)` | 底层按 `@backingInt` 索引，紧凑且 O(1) |
| 定长位集合 | `std.bit_set.Integer(n)` / `.Array` | 用 `.empty` / `.full` 初始化 |
| 面向缓存的 SoA 动态数组 | `std.MultiArrayList(T)` | 每个结构体字段单独存连续数组 |
| 无序/有序哈希表（保序遍历） | `std.array_hash_map.Auto` / `.String` | 连续存储 `keys()` / `values()` |

> **下一步**：字符串切分/查找/字节序见 [std.mem](/stdlib/mem/)，格式化与解析见 [std.fmt](/stdlib/fmt/)，JSON 见 [std.json](/stdlib/json/)。想看手写 LRU 与线程安全队列，见 [数据结构实战](/stdlib/data-structures/)。
