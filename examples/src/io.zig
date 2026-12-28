//! 对应文章: content/stdlib/io.smd
//! 由文章中的 zig 代码块按顺序组装: 补齐默认上下文 (std/Io)。
//! 本篇原文无 test, 代码块是 main 与函数内片段; 适配说明:
//! - 第 2 节 main 改为普通函数 stdoutDemo(io), 不在 test 中调用 (避免污染输出);
//! - 第 3 节内存流片段包成 test, 补 gpa = std.testing.allocator 及断言;
//! - 第 4 节文件片段包成 test: io/gpa 补为 std.testing.io/allocator,
//!   目录由 cwd 改为 tmpDir (避免在仓库根目录建/删文件, 逻辑不变),
//!   按行打印改为收集断言;
//! - 第 5 节目录遍历片段包成 test: 遍历 tmpDir 并断言条目, 代替打印。

const std = @import("std");
const Io = std.Io;

// 文章原文是 pub fn main(init: std.process.Init) !void, 这里改成普通函数
pub fn stdoutDemo(io: Io) !void {
    // 1) 无缓冲直写：适合一次性吐出字符串
    try Io.File.stdout().writeStreamingAll(io, "hello raw\n");

    // 2) 带缓冲格式化输出：对 stdout/stderr/管道推荐用 writerStreaming。
    //    File.writer 是 positional（pwrite，偏移从 0 开始）：stdout 被重定向到
    //    文件时可能覆盖已有内容；writerStreaming 是顺序写，不碰偏移。
    var out_buf: [1024]u8 = undefined;
    var fw = Io.File.stdout().writerStreaming(io, &out_buf);
    const out = &fw.interface;
    try out.print("formatted: {d} + {d} = {d}\n", .{ 1, 2, 3 });
    try out.flush(); // 必须 flush！否则数据还留在用户态缓冲里（flush 只是交给 OS，不等于落盘）
}

test "memory writer fixed and allocating" {
    const gpa = std.testing.allocator;

    // A) 栈上定长缓冲：零堆分配，超长直接报错
    var stack_buf: [64]u8 = undefined;
    var fixed = Io.Writer.fixed(&stack_buf);
    try fixed.print("id={d},tag={s}", .{ 42, "zig" });
    const s1: []const u8 = fixed.buffered(); // "id=42,tag=zig"
    try std.testing.expectEqualStrings("id=42,tag=zig", s1);

    // B) 动态扩容（类似 StringBuilder）：适合长度未知的输出
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try aw.writer.print("dynamic len={d}", .{12345});
    const s2: []const u8 = aw.written(); // "dynamic len=12345"
    try std.testing.expectEqualStrings("dynamic len=12345", s2);
}

test "file write, read whole and read lines" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = tmp.dir; // 文章原文是 Io.Dir.cwd(), 这里换 tmpDir 隔离
    const path = "znotes_io_demo.txt";

    // 写入文件（自动创建/覆盖）
    try cwd.writeFile(io, .{
        .sub_path = path,
        .data = "line1\nline2\nline3\n",
    });
    defer cwd.deleteFile(io, path) catch {};

    // 1) 小文件整读：记得设上限，防止意外读到超大文件
    const content = try cwd.readFileAlloc(io, path, gpa, .limited(1024 * 1024));
    defer gpa.free(content);
    try std.testing.expectEqualStrings("line1\nline2\nline3\n", content);

    // 2) 大文件按行流式读取
    const file = try cwd.openFile(io, path, .{});
    defer file.close(io);

    var rbuf: [256]u8 = undefined;
    var fr = file.reader(io, &rbuf);
    const reader = &fr.interface;

    var line_count: usize = 0;
    while (try reader.takeDelimiter('\n')) |raw| {
        // raw 是指向 rbuf 的临时切片，只在下一次读之前有效，跨轮使用需要自己 dupe
        // CRLF 文件的行尾还会残留 '\r'（takeDelimiter 只去掉 '\n'），需要时 trimEnd
        const line = std.mem.trimEnd(u8, raw, "\r");
        line_count += 1;
        if (line_count == 1) try std.testing.expectEqualStrings("line1", line);
        if (line_count == 3) try std.testing.expectEqualStrings("line3", line);
    }
    try std.testing.expectEqual(@as(usize, 3), line_count);
}

test "directory iteration" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "a" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "b" });

    var dir = try tmp.dir.openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);

    var it = dir.iterate();
    var count: usize = 0;
    while (try it.next(io)) |entry| {
        // entry.name 指向迭代器内部缓冲，下一轮 next() 后失效，要保存必须 dupe
        // entry.kind 在某些文件系统上可能是 .unknown，关键判断用 statFile 复核
        const kind = if (entry.kind == .unknown)
            (try dir.statFile(io, entry.name, .{})).kind
        else
            entry.kind;
        try std.testing.expectEqual(Io.File.Kind.file, kind);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), count);
}
