---
title: "minigrep：CLI 分层与可测试架构"
description: "亲手做一个命令行文本搜索小工具，学会把参数解析、搜索逻辑和文件 I/O 拆开，让核心代码不用碰磁盘就能跑单测。"
---

## 1. 我们要做什么，怎么用？

我们要实现一个迷你版 `grep`，叫 **`minigrep`**：给它一个关键词和一个文件路径，它就把文件里所有包含这个关键词的行连同行号一起打印出来；加上 `-i` 参数就忽略 **ASCII 大小写**（不含 Unicode 大小写折叠）。

> 仓库内直接运行单测：`zig test examples/src/minigrep.zig`。下面的 `zig build run` 是自建独立项目后的运行示例（工作目录为你的 `minigrep/` 项目根目录）：

```sh
# 区分大小写搜索 README.md 里包含 "zig" 的行
zig build run -- zig README.md

# 加上 -i 忽略 ASCII 大小写
zig build run -- -i zig README.md
```

假设 `a.txt` 里有三行内容（`Hello Zig`、`hello rust`、`ZIG lang`），执行 `-i zig a.txt` 会输出：

```
1: Hello Zig
3: ZIG lang
```

## 2. 提前看一眼用到的标准库 API

本篇把参数解析、流式读写和单元测试串成一个完整 CLI；各模块专题见 [std.process](/stdlib/process/)、[std.Io](/stdlib/io/)、[std.mem](/stdlib/mem/) 与 [测试进阶](/stdlib/testing/)：

| API | 专题参考 | 干什么用 |
|---|---|---|
| `init.minimal.args.toSlice` | [std.process](/stdlib/process/) | 拿到跨平台命令行参数切片 |
| `Io.Dir.cwd().openFile` / `file.reader` / `takeDelimiter` | [std.Io](/stdlib/io/#files) | 打开文件、建缓冲读取器、按行读取 |
| `Io.File.stdout().writerStreaming` / `flush` | [std.Io](/stdlib/io/) | 带缓冲地往终端 stdout 打印 |
| `Io.Writer.Allocating` | [std.Io](/stdlib/io/) | 内存里的动态输出流（单测里用来“接住”输出） |
| `std.mem.eql` / `std.mem.find` | [std.mem](/stdlib/mem/) | 判断字符串相等、查找子串位置 |
| `Io.Reader.fixed` | [std.Io](/stdlib/io/) | 把一段内存字符串包装成只读流 `*Io.Reader`，单测神器 |
| `std.ascii.findIgnoreCase` | [std.mem](/stdlib/mem/) | 忽略 ASCII 大小写查找子串（0.17 起替代已移除的 `indexOfIgnoreCase`） |
| `std.testing.expect*` | [测试进阶](/stdlib/testing/) | 单元测试断言：`expectEqual` 比数值，`expectEqualStrings` 比字符串，`expectError` 断言应该报错 |

## 3. 为什么要分层，而不是全写进 `main.zig`？

刚学一门语言时，最顺手的写法就是打开 `main.zig`，从头到尾顺着写：读参数 → 开文件 → 循环读行 → 判断匹配 → 打印。功能能跑，但一旦想改点东西（比如加 `-i`、或者想自动测一下边界情况），就会发现**每改一行都得手敲命令、准备测试文件**，非常痛苦。

稍微换个思路，按“谁依赖谁”拆成三层，代码会清爽很多：

```
minigrep/
├── build.zig
└── src/
    ├── main.zig      # 胶水层：接参数、开文件、调 core、flush 输出
    ├── config.zig    # 参数层：[]const []const u8 -> Config（纯函数）
    └── search.zig    # 核心层：匹配逻辑 + runSearch(*Io.Reader, *Io.Writer)
```

数据流动的方向非常直白：

1. `main.zig` 拿到命令行参数，交给 `config.zig` 解析成干净的结构体 `Config`；
2. `main.zig` 打开目标文件和 stdout，把它们对应的 `*Io.Reader` 和 `*Io.Writer` 传给 `search.zig`；
3. `search.zig` 一边从 `reader` 读一行，一边判断匹不匹配，匹配就把结果写进 `writer`。

好处显而易见：**`config.zig` 和 `search.zig` 完全不知道操作系统、文件、终端长什么样**。生产环境传真文件，单元测试传内存字符串，两套场景无缝复用同一份代码。

## 4. 第一层：参数解析（`config.zig`）

这层只做一件事：把命令行传进来的字符串数组翻译成程序好用的 `Config`。注意 `args[0]` 永远是程序自己的名字，所以循环从 `args[1..]` 开始。

```zig
const std = @import("std");

pub const Config = struct {
    query: []const u8,
    path: []const u8,
    ignore_case: bool = false,
};

pub const ParseError = error{MissingArgs};

/// 纯函数：不碰全局环境，随便传切片就能单测
pub fn parseArgs(args: []const []const u8) ParseError!Config {
    if (args.len == 0) return error.MissingArgs;

    var ignore_case = false;
    var pos: [2][]const u8 = undefined;
    var n: usize = 0;

    // 跳过 argv[0]（程序名）
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "-i")) {
            ignore_case = true;
        } else if (n < 2) {
            pos[n] = arg;
            n += 1;
        } // 多余的位置参数按极简实现约定忽略
    }
    if (n < 2) return error.MissingArgs;
    return .{ .query = pos[0], .path = pos[1], .ignore_case = ignore_case };
}
```

这里故意没有在函数内部去调用 `std.process` 获取全局参数，因为那样测试时就没法随便伪造输入了。收一个普通的 `[]const []const u8` 切片，想怎么测就怎么测。

## 5. 第二层：核心搜索逻辑（`search.zig`）

好消息是标准库直接提供了 `std.ascii.findIgnoreCase`（0.17 起替代了已移除的 `indexOfIgnoreCase`），区分大小写则用 `std.mem.find`。再看 `runSearch`：它接收的不是文件路径，也不是 `Io.File`，而是抽象的 `*Io.Reader` 和 `*Io.Writer`。只要能按行读、能往里写，不管是文件、管道还是内存，它都能干活。

```zig
const std = @import("std");
const Io = std.Io;

/// 纯函数：单行匹配逻辑
pub fn lineMatches(line: []const u8, query: []const u8, ignore_case: bool) bool {
    if (ignore_case) {
        return std.ascii.findIgnoreCase(line, query) != null;
    }
    return std.mem.find(u8, line, query) != null;
}

/// 核心业务：只依赖抽象 *Io.Reader / *Io.Writer，不绑死文件或 stdout
pub fn runSearch(reader: *Io.Reader, writer: *Io.Writer, query: []const u8, ignore_case: bool) !usize {
    var line_no: usize = 0;
    var hits: usize = 0;
    // 单行长度受 reader buffer 限制（超出返回 StreamTooLong）；CRLF 行尾会保留 '\r'
    while (try reader.takeDelimiter('\n')) |line| {
        line_no += 1;
        if (lineMatches(line, query, ignore_case)) {
            hits += 1;
            try writer.print("{d}: {s}\n", .{ line_no, line });
        }
    }
    return hits;
}
```

> 小提醒：`std.ascii.findIgnoreCase` 只针对 ASCII 字节（0–127）忽略大小写；若需要自己做滑动窗口切片，推荐写成 `haystack[i..][0..needle.len]` 而不是 `haystack[i .. i + needle.len]`，避免潜在整数加法溢出。

## 6. 第三层：薄入口（`main.zig`）

前面两层写好后，`main.zig` 就只剩“接线”工作了——申请资源、配好 `defer` 释放、调用核心函数。整个文件不到 25 行，读起来毫无压力：

```zig
const std = @import("std");
const Io = std.Io;
const config = @import("config.zig");
const search = @import("search.zig");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const cfg = try config.parseArgs(args);

    const file = try Io.Dir.cwd().openFile(io, cfg.path, .{});
    defer file.close(io);

    var rbuf: [4096]u8 = undefined;
    var fr = file.reader(io, &rbuf);

    var wbuf: [4096]u8 = undefined;
    var fw = Io.File.stdout().writerStreaming(io, &wbuf);
    defer fw.interface.flush() catch {};

    _ = try search.runSearch(&fr.interface, &fw.interface, cfg.query, cfg.ignore_case);
}
```

如果哪天你想给 `minigrep` 加上“支持从管道 `stdin` 读取”的功能，根本不用碰 `search.zig`——只需要在 `main.zig` 里把 `Io.File.stdin().readerStreaming(io, &rbuf)` 传进同一个 `runSearch` 就行。

## 7. 单元测试：零磁盘 I/O 秒跑验证

前面费点心思解耦，回报就在这里。测试 `runSearch` 时，我们用 `Io.Reader.fixed` 造一个“假输入文件”，用 `Io.Writer.Allocating` 造一个“假 stdout”，不用建临时文件也不用删垃圾：

```zig
test "parseArgs basic and -i flag" {
    const c1 = try parseArgs(&.{ "minigrep", "zig", "README.md" });
    try std.testing.expectEqualStrings("zig", c1.query);
    try std.testing.expectEqualStrings("README.md", c1.path);
    try std.testing.expect(!c1.ignore_case);

    const c2 = try parseArgs(&.{ "minigrep", "-i", "zig", "a.txt" });
    try std.testing.expect(c2.ignore_case);
    try std.testing.expectError(error.MissingArgs, parseArgs(&.{}));
    try std.testing.expectError(error.MissingArgs, parseArgs(&.{ "minigrep", "only_one" }));
}

test "runSearch decoupled with in-memory reader/writer" {
    const input = "Hello Zig\nhello rust\nZIG lang\n";
    var r = Io.Reader.fixed(input);
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();

    const hits = try runSearch(&r, &aw.writer, "zig", true);
    try std.testing.expectEqual(@as(usize, 2), hits);
    try std.testing.expectEqualStrings("1: Hello Zig\n3: ZIG lang\n", aw.written());
}
```

## 8. 小结

以后写 CLI 工具，都可以直接套这套模板：
- `config.zig` 管“输入什么参数”，只接切片、只做解析；
- 核心模块管“怎么处理数据”，只接 `*Io.Reader` / `*Io.Writer`；
- `main.zig` 管“真文件、真终端、资源释放”，尽量薄到一眼望穿。
