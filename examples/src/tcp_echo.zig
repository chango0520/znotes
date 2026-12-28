//! 对应文章: content/projects/tcp-echo.smd
//! 文章把代码拆成 protocol.zig / server.zig / main.zig 讲,其中
//! protocol.zig 与 server.zig 给了完整代码,main.zig 只在目录树里提了一句
//! "入口:读取端口配置,启动 runServer",没有给出代码。
//! 这里合并成单文件,main 为几行胶水(已标注),其余忠实于文章。
//! 验证: zig test examples/src/tcp_echo.zig

const std = @import("std");
const Io = std.Io;

// ---------------------------------------------------------------------------
// 原 protocol.zig:协议层,只管怎么对话
// ---------------------------------------------------------------------------

/// 协议层:只依赖 *Io.Reader / *Io.Writer,不依赖 socket
/// 返回处理的有效消息行数
pub fn handleSession(reader: *Io.Reader, writer: *Io.Writer) !usize {
    var count: usize = 0;
    while (try reader.takeDelimiter('\n')) |raw| {
        // 兼容 telnet / Windows 客户端发来的 \r\n
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.eql(u8, line, "quit")) {
            try writer.writeAll("bye\n");
            try writer.flush();
            break;
        }
        count += 1;
        try writer.print("echo: {s}\n", .{line});
        try writer.flush(); // 交互协议每条响应都必须 flush
    }
    return count;
}

// ---------------------------------------------------------------------------
// 原 server.zig:传输层,只管连接和并发
// (文章代码块未带 import,默认上下文 std/Io 已在文件头补上)
// ---------------------------------------------------------------------------

/// 传输层:负责把 Stream 适配成 Reader / Writer,并保证 close
pub fn serveClient(io: Io, stream: Io.net.Stream) void {
    defer stream.close(io);

    // rbuf 同时决定单行上限，超 1024 字节会返回 error.StreamTooLong 并断开连接
    var rbuf: [1024]u8 = undefined;
    var wbuf: [1024]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    var sw = stream.writer(io, &wbuf);

    _ = handleSession(&sr.interface, &sw.interface) catch |err| {
        std.log.warn("client error: {t}", .{err});
    };
}

pub fn runServer(io: Io, port: u16) !void {
    const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", port);
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);

    std.log.info("listening on 127.0.0.1:{d}", .{port});
    while (true) {
        const stream = server.accept(io) catch |err| {
            std.log.err("accept failed: {t}", .{err});
            continue;
        };
        const t = std.Thread.spawn(.{}, serveClient, .{ io, stream }) catch |err| {
            // 线程创建失败时必须手动关 socket,否则泄漏文件描述符!
            stream.close(io);
            std.log.err("spawn failed: {t}", .{err});
            continue;
        };
        t.detach();
    }
}

// ---------------------------------------------------------------------------
// main.zig:文章未给代码,以下为胶水(仿 http-server 篇的入口写法,
// 默认端口 8080,可传参覆盖),仅为让示例能作为可执行文件跑起来。
// ---------------------------------------------------------------------------

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var port: u16 = 8080;
    if (args.len >= 2) {
        port = std.fmt.parseUnsigned(u16, args[1], 10) catch {
            std.log.err("usage: {s} [port]", .{args[0]});
            return error.InvalidPort;
        };
    }

    try runServer(io, port);
}

// ---------------------------------------------------------------------------
// 文章第 6 节的单元测试
// ---------------------------------------------------------------------------

test "handleSession without real socket" {
    const raw = "hello\r\nzig\nquit\nignored\n";
    var r = Io.Reader.fixed(raw);
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();

    const n = try handleSession(&r, &aw.writer);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("echo: hello\necho: zig\nbye\n", aw.written());
}
