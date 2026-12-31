// 对应笔记：content/syntax.smd（Zig 语法速查）
// 速查以片段为主，这里只收录可独立验证的片段：2026-12-31 按 ziglings
// 知识点对照补入速查的那批（位运算、循环表达式、字面量、哨兵、
// 匿名结构体、comptime 细节、packed union 等），保证补进去的代码真能跑。
const std = @import("std");
const testing = std.testing;

test "位运算与标志位" {
    var flags: u8 = 0;
    flags |= 1 << 3; // 置位 set
    try testing.expect(flags & (1 << 3) != 0); // 测试 test
    flags ^= 1 << 3; // 翻转 toggle
    try testing.expectEqual(@as(u8, 0), flags);
    flags |= 0b1111;
    flags &= ~@as(u8, 1 << 1); // 清位 clear
    try testing.expectEqual(@as(u8, 0b1101), flags);
    try testing.expectEqual(@as(u8, 0b0000_0001), @bitReverse(@as(u8, 0b1000_0000)));
    try testing.expectEqual(@as(u8, 3), @popCount(@as(u8, 0b1011)));
}

test "循环表达式：break 带值与循环 else" {
    const found = for ([_]u8{ 1, 2, 3 }) |v| {
        if (v == 2) break v;
    } else 0;
    try testing.expectEqual(@as(u8, 2), found);

    const missing = for ([_]u8{ 1, 2, 3 }) |v| {
        if (v == 9) break v;
    } else 0;
    try testing.expectEqual(@as(u8, 0), missing);

    const x = while (false) break 1 else 9;
    try testing.expectEqual(@as(u8, 9), x);
}

test "标签 continue 跳到外层下一轮" {
    var count: u8 = 0;
    outer: for (0..3) |_| {
        for (0..3) |j| {
            if (j == 1) continue :outer;
            count += 1;
        }
    }
    try testing.expectEqual(@as(u8, 3), count); // 每轮外层只数到 j=0
}

test "for 多对象迭代与无界 range" {
    const a = [_]u8{ 1, 2, 3 };
    const b = [_]u8{ 10, 20, 30 };
    var sum: u16 = 0;
    for (a, b, 0..) |x, y, i| {
        _ = i;
        sum += x + y;
    }
    try testing.expectEqual(@as(u16, 66), sum);

    var idx_sum: u8 = 0;
    for (a, 500..) |_, i| { // 无界 range 只能和有界对象配对，常作起始下标
        idx_sum += @truncate(i - 500);
    }
    try testing.expectEqual(@as(u8, 3), idx_sum); // 0+1+2
}

test "字面量：进制、下划线、字符与码点" {
    try testing.expectEqual(@as(u8, 65), 0x41);
    try testing.expectEqual(@as(u8, 65), 0o101);
    try testing.expectEqual(@as(u8, 65), 0b100_0001);
    try testing.expectEqual(@as(u8, 65), 'A');
    try testing.expectEqual(@as(u21, 0x41), '\u{0041}');
    try testing.expectEqual(@as(u32, 14_689_520), 14689520);
    try testing.expectEqual(@as(f32, 1200), 1.2e+3);
}

test "除法家族的符号规则" {
    try testing.expectEqual(@as(i32, -3), @divTrunc(-7, 2));
    try testing.expectEqual(@as(i32, -4), @divFloor(-7, 2));
    try testing.expectEqual(@as(i32, -3), @divCeil(-7, 2));
    try testing.expectEqual(@as(i32, -1), @rem(-7, 2)); // 符号随被除数
    try testing.expectEqual(@as(i32, 1), @mod(-7, 2)); // 符号随除数
}

test "多行字符串无转义" {
    const text =
        \\第一行 "引号" 直接写
        \\第二行 \ 反斜杠也直接写
    ;
    try testing.expect(std.mem.startsWith(u8, text, "第一行"));
    try testing.expect(std.mem.find(u8, text, "\n第二行") != null);
}

test "哨兵切片：len 不含哨兵但保证末尾是哨兵" {
    const s: [:0]const u8 = "hi";
    try testing.expectEqual(@as(usize, 2), s.len);
    try testing.expectEqual(@as(u8, 0), s[s.len]);
    const p: [*:0]const u8 = s.ptr; // 哨兵切片的 ptr 是哨兵多元素指针
    try testing.expectEqualStrings("hi", std.mem.span(p));
}

test "引号标识符" {
    const Weird = struct { @"error": u8 = 1, @"55_cows": u8 = 55 };
    const w: Weird = .{};
    try testing.expectEqual(@as(u8, 1), w.@"error");
    try testing.expectEqual(@as(u8, 55), w.@"55_cows");
}

test "匿名结构体、元组与匿名列表" {
    const a = .{ .x = 1, .y = 2 }; // 匿名结构体字面量
    try testing.expectEqual(@as(u8, 1), a.x);
    const b = .{ false, @as(u32, 15) }; // 元组
    try testing.expectEqual(@as(u32, 15), b[1]);
    const c: [3]u32 = .{ 10, 20, 30 }; // 有数组目标类型：匿名列表
    try testing.expectEqual(@as(u32, 20), c[1]);
    const d = .{ 10, 20, 30 }; // 无目标类型：元组，不是数组
    try testing.expectEqual(@as(u8, 30), d[2]);
}

test "错误集合并" {
    const A = error{NotFound};
    const B = error{Denied};
    const E = A || B;
    const v: E!u8 = error.Denied;
    try testing.expectError(error.Denied, v);
}

test "comptime var 与 inline while" {
    comptime var cv: u8 = 0;
    comptime var total: u8 = 0;
    inline while (cv < 3) : (cv += 1) {
        total += cv;
    }
    try testing.expectEqual(@as(u8, 3), total); // 0+1+2，编译期算完
}

test "@tagName 与 comptimePrint" {
    const Animal = enum { Mouse, Llama };
    try testing.expectEqualStrings("Llama", @tagName(Animal.Llama));
    const msg = std.fmt.comptimePrint("n={d}", .{42});
    try testing.expectEqualStrings("n=42", msg);
}

test "packed union 按位模式重解释" {
    const U = packed union { a: u8, b: i8 };
    var u: U = .{ .a = 0xff };
    try testing.expectEqual(@as(i8, -1), u.b); // 无 tag，任意字段都可读
    u.b = 1;
    try testing.expectEqual(@as(u8, 1), u.a);
    try testing.expectEqual(@as(usize, 8), @bitSizeOf(U));
}

test "格式化对齐与填充" {
    var buf: [32]u8 = undefined;
    const s = try std.mem.print(&buf, "{d:>3}|{s:*^7}|{x:0>4}", .{ 7, "hi", 0x1a });
    try testing.expectEqualStrings("  7|**hi***|001a", s);
}

test "tokenizeAny 用分隔符集合切分" {
    var it = std.mem.tokenizeAny(u8, "a,b;c d", ",; ");
    try testing.expectEqualStrings("a", it.next().?);
    try testing.expectEqualStrings("b", it.next().?);
    try testing.expectEqualStrings("c", it.next().?);
    try testing.expectEqualStrings("d", it.next().?);
    try testing.expect(it.next() == null);
}
