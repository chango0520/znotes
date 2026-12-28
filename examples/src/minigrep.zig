//! 对应文章: content/projects/minigrep.smd
//! 文章把代码拆成 config.zig / search.zig / main.zig 三个文件讲,
//! 这里合并成单文件自包含示例,每段注释标明原本属于哪个文件。
//! 验证: zig test examples/src/minigrep.zig

const std = @import("std");
const Io = std.Io;

// ---------------------------------------------------------------------------
// 原 config.zig:参数解析层
// ---------------------------------------------------------------------------

pub const Config = struct {
    query: []const u8,
    path: []const u8,
    ignore_case: bool = false,
};

pub const ParseError = error{MissingArgs};

/// 纯函数:不碰全局环境,随便传切片就能单测
pub fn parseArgs(args: []const []const u8) ParseError!Config {
    // 暴露为纯函数时自带空切片防护，避免 args[1..] panic
    if (args.len == 0) return error.MissingArgs;

    var ignore_case = false;
    var pos: [2][]const u8 = undefined;
    var n: usize = 0;

    // 跳过 argv[0](程序名)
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

// ---------------------------------------------------------------------------
// 原 search.zig:核心搜索逻辑
// ---------------------------------------------------------------------------

/// 纯函数:单行匹配逻辑
pub fn lineMatches(line: []const u8, query: []const u8, ignore_case: bool) bool {
    if (ignore_case) {
        return std.ascii.findIgnoreCase(line, query) != null;
    }
    return std.mem.find(u8, line, query) != null;
}

/// 核心业务:只依赖抽象 *Io.Reader / *Io.Writer,不绑死文件或 stdout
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

// ---------------------------------------------------------------------------
// 原 main.zig:薄入口(文章里通过 @import("config.zig") / @import("search.zig")
// 引用上面两层,合并后改为直接调用)
// ---------------------------------------------------------------------------

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const cfg = try parseArgs(args);

    const file = try Io.Dir.cwd().openFile(io, cfg.path, .{});
    defer file.close(io);

    var rbuf: [4096]u8 = undefined;
    var fr = file.reader(io, &rbuf);

    var wbuf: [4096]u8 = undefined;
    var fw = Io.File.stdout().writerStreaming(io, &wbuf);
    defer fw.interface.flush() catch {};

    _ = try runSearch(&fr.interface, &fw.interface, cfg.query, cfg.ignore_case);
}

// ---------------------------------------------------------------------------
// 文章第 7 节的单元测试(原文把 config/search 两个文件的 test 拼在一起展示,
// 合并成单文件后可直接运行)
// ---------------------------------------------------------------------------

test "parseArgs basic and -i flag" {
    const c1 = try parseArgs(&.{ "minigrep", "zig", "README.md" });
    try std.testing.expectEqualStrings("zig", c1.query);
    try std.testing.expectEqualStrings("README.md", c1.path);
    try std.testing.expect(!c1.ignore_case);

    const c2 = try parseArgs(&.{ "minigrep", "-i", "zig", "a.txt" });
    try std.testing.expect(c2.ignore_case);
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
