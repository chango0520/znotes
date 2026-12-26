//! 对应文章: content/stdlib/allocators.smd
//! 由文章中的 zig 代码块按顺序组装: 补齐默认上下文 (std), 去除重复 import。
//! 文章全部代码块均为完整 test/函数, 无跳过内容。

const std = @import("std");

test "SafeAllocator leak check" {
    // 0.17 起用 SafeAllocator 替代 DebugAllocator（不再是泛型，显式传 backing allocator）
    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    // deinit() 返回泄漏数量（usize），不再是 .ok / .leak 枚举
    defer std.debug.assert(safe.deinit() == 0);
    const a = safe.allocator();

    const buf = try a.alloc(u32, 4);
    defer a.free(buf);
    buf[0] = 99;
    try std.testing.expectEqual(@as(u32, 99), buf[0]);
}

test "ArenaAllocator batch free" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit(); // 一次释放期间所有申请
    const a = arena.allocator();

    // 0.17 起推荐直接调分配器的 print 方法，替代旧的 std.fmt.allocPrint
    const s1 = try a.print("user-{d}", .{1});
    const s2 = try a.print("user-{d}", .{2});
    try std.testing.expectEqualStrings("user-1", s1);
    try std.testing.expectEqualStrings("user-2", s2);

    // 若是在循环里复用（如每轮请求）：保留底层块，减少向系统反复申请
    _ = arena.reset(.retain_capacity);
    // 注意: reset 之后 s1/s2 全部失效, 不能再读; 下一轮重新申请
}

test "FixedBufferAllocator no heap" {
    var backing: [128]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&backing);
    const a = fba.allocator();

    const data = try a.alloc(u8, 64);
    @memset(data, 'Z');
    try std.testing.expectEqual(@as(u8, 'Z'), data[63]);

    // 放不下直接返回 error.OutOfMemory，绝不会偷偷去堆上申请
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 128));
}

test "BufferFirstAllocator stack then heap" {
    var stack_buf: [64]u8 = undefined;
    var bfa: std.heap.BufferFirstAllocator = .init(&stack_buf, std.testing.allocator);
    const a = bfa.allocator();

    // 小分配落在栈缓冲内
    const small = try a.alloc(u8, 16);
    defer a.free(small);
    try std.testing.expect(@intFromPtr(small.ptr) >= @intFromPtr(&stack_buf));
    try std.testing.expect(@intFromPtr(small.ptr) < @intFromPtr(&stack_buf) + stack_buf.len);

    // 超过栈缓冲的大分配回退到堆, 指针落在缓冲之外
    const big = try a.alloc(u8, 256);
    defer a.free(big);
    try std.testing.expect(@intFromPtr(big.ptr) < @intFromPtr(&stack_buf) or
        @intFromPtr(big.ptr) >= @intFromPtr(&stack_buf) + stack_buf.len);
    @memset(big, 'B');
    try std.testing.expectEqual(@as(u8, 'B'), big[255]);
}

// 惯例：返回值拥有堆内存时，函数名带上 Alloc 后缀，提醒调用方负责 free
fn makeGreetingAlloc(gpa: std.mem.Allocator, name: []const u8) ![]u8 {
    return gpa.print("hi, {s}!", .{name});
}

test "ownership convention" {
    const gpa = std.testing.allocator;
    const msg = try makeGreetingAlloc(gpa, "zig");
    defer gpa.free(msg);
    try std.testing.expectEqualStrings("hi, zig!", msg);
}
