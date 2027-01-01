---
title: "测试进阶：表驱动、临时目录、内存流与分配失败"
description: "把 zig test 用到位：断言组合、表驱动测试、tmpDir、自定义内存流，以及用 FailingAllocator 验证 OOM 路径。"
---

## 1. 断言工具箱

`std.testing` 里常用的断言远不止 `expectEqual`：

| 断言 | 用途 |
|---|---|
| `expectEqual(expected, actual)` | 数值、枚举、布尔、指针等相等 |
| `expectEqualStrings(expected, actual)` | 字符串内容相等，失败时打印差异位置 |
| `expectEqualSlices(T, expected, actual)` | 切片逐元素比较 |
| `expectStringStartsWith` / `expectStringEndsWith` | 前缀/后缀匹配 |
| `expectFmt(expected, template, args)` | 一次性检查格式化结果 |
| `expectError(expected_error, expr)` | 断言返回指定错误 |
| `expect(ok)` | 通用布尔断言 |

```zig
const std = @import("std");

test "string and slice assertions" {
    try std.testing.expectEqualStrings("znotes-docs", "znotes-docs");
    try std.testing.expectStringStartsWith("znotes-docs", "znotes-");
    try std.testing.expectStringEndsWith("znotes-docs", "docs");
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, &.{ 1, 2, 3 });
    try std.testing.expectFmt("port=8080", "port={d}", .{8080});
    try std.testing.expect(1 + 1 == 2);
}
```

> 断言参数顺序是 **期望值在前、实际值在后**。反了虽然大多仍能跑，但失败信息里的 expected/found 会对调，排错时很误导。

## 2. 表驱动测试：一组输入一次跑完

把一个函数的正常路径和错误路径做成数组，用 `for` 批量断言，既省代码又能清晰看到第几个 case 挂了：

```zig
const std = @import("std");

pub fn parsePort(raw: []const u8) !u16 {
    if (raw.len == 0) return error.Empty;
    if (raw[0] == '-') return error.Negative;
    return std.fmt.parseUnsigned(u16, raw, 10);
}

test "table driven parsePort" {
    const Case = struct {
        input: []const u8,
        expected: ?u16 = null,
        expected_error: ?anyerror = null,
    };
    const cases = [_]Case{
        .{ .input = "8080", .expected = 8080 },
        .{ .input = "0", .expected = 0 },
        .{ .input = "", .expected_error = error.Empty },
        .{ .input = "-1", .expected_error = error.Negative },
        .{ .input = "70000", .expected_error = error.Overflow },
        .{ .input = "abc", .expected_error = error.InvalidCharacter },
    };

    for (cases, 0..) |c, i| {
        // 失败时把 case 序号和输入打出来, 否则只看到同一行断言, 不知道挂的是哪组
        errdefer std.debug.print("case {d} failed: input=\"{s}\"\n", .{ i, c.input });
        if (c.expected_error) |expected_err| {
            try std.testing.expectError(expected_err, parsePort(c.input));
        } else {
            try std.testing.expectEqual(c.expected.?, try parsePort(c.input));
        }
    }
}
```

错误 case 用 `?anyerror` 记录期望错误，成功 case 用 `?u16` 记录期望值。注意断言输出只会指出失败的那行代码，所有 case 共用同一行——不加上面那句 `errdefer` 打印，挂的时候根本看不出是第几组输入。

## 3. 内存流测 I/O：不碰磁盘

凡是接收 `*Io.Reader` / `*Io.Writer` 的函数，都可以用 `Io.Reader.fixed` + `Io.Writer.Allocating` 在内存里测：

```zig
const std = @import("std");
const Io = std.Io;

test "in-memory io test" {
    const gpa = std.testing.allocator;
    var reader = Io.Reader.fixed("hello\nworld\n");
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    while (try reader.takeDelimiter('\n')) |line| {
        try aw.writer.print("[{s}]", .{line});
    }
    try std.testing.expectEqualStrings("[hello][world]", aw.written());
}
```

这就是 minigrep、TCP Echo 和 HTTP 协议层都能零端口、零临时文件跑单测的原因。

## 4. 文件系统测试：std.testing.tmpDir

真正需要测文件读写/目录遍历时，用 `std.testing.tmpDir` 创建一个隔离目录，测试结束 `cleanup()` 自动递归删除：

```zig
const std = @import("std");
const Io = std.Io;

test "tmpDir file test" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "zig\n" });
    const data = try tmp.dir.readFileAlloc(io, "notes.txt", gpa, .limited(1024));
    defer gpa.free(data);

    try std.testing.expectEqualStrings("zig\n", data);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, data, "\n"), '\n');
    try std.testing.expectEqualStrings("zig", lines.next().?);
    try std.testing.expectEqual(null, lines.next());
}
```

需要遍历目录时写 `std.testing.tmpDir(.{ .iterate = true })`，和普通 `openDir` 一样要打开迭代权限。

## 5. 分配失败与泄漏检测

`std.testing.allocator` 会在每个测试结束时检查泄漏、重复释放和越界。想验证“内存不足时也能正确释放已申请资源”，用 `std.testing.checkAllAllocationFailures` 最省心：它会先跑一遍统计分配次数，然后让第 0、1、2… 次分配依次失败，每次都必须干净返回 `error.OutOfMemory`：

```zig
const std = @import("std");

fn buildMessage(gpa: std.mem.Allocator, name: []const u8) ![]u8 {
    const copy = try gpa.dupe(u8, name);
    defer gpa.free(copy);
    return gpa.print("hello, {s}!", .{copy});
}

fn testBuildMessage(gpa: std.mem.Allocator) !void {
    const msg = try buildMessage(gpa, "zig");
    defer gpa.free(msg);
    try std.testing.expectEqualStrings("hello, zig!", msg);
}

test "all allocation failures are handled" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, testBuildMessage, .{});
}
```

只想手动控制“第 N 次分配失败”时，可以直接用 `std.testing.FailingAllocator`：

```zig
const std = @import("std");

test "failing allocator returns OutOfMemory" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .fail_index = 0, // 第一次分配就失败
    });
    const gpa = failing.allocator();
    try std.testing.expectError(error.OutOfMemory, gpa.alloc(u8, 8));
}
```

> `checkAllAllocationFailures` 要求被测函数的内存分配次数是确定性的，并且在 OOM 时必须返回 `error.OutOfMemory`，否则会报 `SwallowedOutOfMemoryError` 或 `NondeterministicMemoryUsage`。

## 6. 时间、随机等不确定因素：抽成纯函数

时间、随机数、系统时钟如果直接写在业务函数里，测试就只能“靠运气”。最实用的办法是把它们变成参数：

```zig
const std = @import("std");

fn isExpired(now_ms: u64, issued_ms: u64, ttl_ms: u64) bool {
    return now_ms >= issued_ms and now_ms - issued_ms > ttl_ms;
}

test "pure function avoids clock dependency" {
    try std.testing.expect(isExpired(2000, 1000, 500));
    try std.testing.expect(!isExpired(1400, 1000, 500));
    try std.testing.expect(!isExpired(500, 1000, 500));
}
```

同样的套路适用于随机数：把抽到的随机值或采样结果作为参数传进去，核心逻辑就是纯函数；I/O 则依赖 `*Io.Reader` / `*Io.Writer`；文件系统用 `tmpDir` 隔离。这样 90% 的逻辑都能在毫秒级单测里覆盖。

## 7. 常用命令与踩坑预警

```sh
# 跑单个文件里的全部测试
zig test src/config.zig

# 只跑名字里包含 parsePort 的测试
zig test src/config.zig --test-filter "parsePort"

# 多模块项目里汇总跑所有测试
zig build test --summary all
```

1. **测试里用 `std.testing.allocator`，别用 `page_allocator`**：前者才会帮你抓泄漏和 double free。
2. **测试之间不要共享可变全局状态**：默认 test runner 在同一进程里是顺序执行的，不存在并行污染；真正的坑是顺序依赖——A 改了全局状态、B 依赖它，用 `--test-filter` 单跑 B 或调整顺序结果就变了。`zig build test` 可以并行跑多个 test 进程（不同模块），但那也救不了进程内的状态耦合。
3. **`tmpDir` 一定要 `defer tmp.cleanup()`**：即使断言失败也会清理；测试多了不至于堆满 `.zig-cache/tmp`。
4. **`checkAllAllocationFailures` 的函数里必须有确定性分配**：不要把随机长度/缓存命中之类的逻辑混进去。
5. **断言失败先看差异行号**：`expectEqualStrings` 会打印 expected/found 和首个不同字节的位置，比手写 `if` 高效得多。
