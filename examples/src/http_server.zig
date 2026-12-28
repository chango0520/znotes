//! 对应文章: content/projects/http-server.smd
//! 文章把代码拆成 protocol.zig / server.zig / main.zig 三个文件讲,
//! 这里合并成单文件自包含示例,每段注释标明原本属于哪个文件。
//! 验证: zig test examples/src/http_server.zig

const std = @import("std");
const Io = std.Io;
const http = std.http;

// ---------------------------------------------------------------------------
// 原 src/protocol.zig:协议层,路由与响应
// ---------------------------------------------------------------------------

pub const Response = struct {
    status: http.Status = .ok,
    body: []const u8,
    content_type: []const u8 = "text/plain; charset=utf-8",
};

pub fn route(method: http.Method, target: []const u8, body_buf: []u8) !Response {
    if (method != .GET and method != .HEAD) {
        return .{ .status = .method_not_allowed, .body = "method not allowed\n" };
    }
    if (std.mem.eql(u8, target, "/")) {
        return .{ .body = "Zig HTTP server\n" };
    }
    if (std.mem.eql(u8, target, "/health")) {
        return .{ .body = "ok\n" };
    }
    if (std.mem.startsWith(u8, target, "/hello/")) {
        const name = target["/hello/".len..];
        if (name.len == 0) {
            return .{ .status = .bad_request, .body = "missing name\n" };
        }
        if (std.mem.findScalar(u8, name, '/') != null) {
            return .{ .status = .not_found, .body = "not found\n" };
        }
        const body = try std.mem.print(body_buf, "hello, {s}\n", .{name});
        return .{ .body = body };
    }
    return .{ .status = .not_found, .body = "not found\n" };
}

pub fn handleConnection(reader: *Io.Reader, writer: *Io.Writer) !void {
    var server = http.Server.init(reader, writer);
    while (true) {
        var req = server.receiveHead() catch |err| switch (err) {
            error.HttpConnectionClosing => return, // 客户端正常关闭 keep-alive 连接
            else => return err,
        };

        var body_buf: [256]u8 = undefined;
        const resp = route(req.head.method, req.head.target, &body_buf) catch |err| switch (err) {
            error.NoSpaceLeft => Response{
                .status = .uri_too_long,
                .body = "name too long\n",
            },
        };

        const headers = [_]http.Header{
            .{ .name = "content-type", .value = resp.content_type },
        };
        try req.respond(resp.body, .{
            .status = resp.status,
            .extra_headers = &headers,
        });

        if (!req.head.keep_alive) return;
    }
}

// ---------------------------------------------------------------------------
// 原 src/server.zig:传输层
// (文章里通过 @import("protocol.zig") 引用协议层,合并后改为直接调用)
// ---------------------------------------------------------------------------

pub fn serveClient(io: Io, stream: Io.net.Stream) void {
    defer stream.close(io);

    var rbuf: [4096]u8 = undefined;
    var wbuf: [4096]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    var sw = stream.writer(io, &wbuf);

    handleConnection(&sr.interface, &sw.interface) catch |err| {
        std.log.warn("http client error: {t}", .{err});
    };
}

pub fn runServer(io: Io, port: u16) !void {
    const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", port);
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);

    std.log.info("listening on http://127.0.0.1:{d}", .{port});
    while (true) {
        const stream = server.accept(io) catch |err| {
            std.log.err("accept failed: {t}", .{err});
            continue;
        };
        const t = std.Thread.spawn(.{}, serveClient, .{ io, stream }) catch |err| {
            stream.close(io);
            std.log.err("spawn failed: {t}", .{err});
            continue;
        };
        t.detach();
    }
}

// ---------------------------------------------------------------------------
// 原 src/main.zig:入口,只负责解析端口
// (文章里通过 @import("server.zig") 引用传输层,合并后改为直接调用)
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
// 文章第 6 节的单元测试(原文接在 src/protocol.zig 后面)
// ---------------------------------------------------------------------------

test "route basic responses" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Zig HTTP server\n", (try route(.GET, "/", &buf)).body);
    try std.testing.expectEqualStrings("ok\n", (try route(.GET, "/health", &buf)).body);
    try std.testing.expectEqualStrings("hello, zig\n", (try route(.GET, "/hello/zig", &buf)).body);
    try std.testing.expectEqual(http.Status.not_found, (try route(.GET, "/nope", &buf)).status);
    try std.testing.expectEqual(http.Status.method_not_allowed, (try route(.POST, "/", &buf)).status);
    try std.testing.expectEqual(http.Status.bad_request, (try route(.GET, "/hello/", &buf)).status);
    try std.testing.expectError(error.NoSpaceLeft, route(.GET, "/hello/very-long-name-that-does-not-fit", buf[0..8]));
}

test "handleConnection supports keep-alive and HEAD" {
    const gpa = std.testing.allocator;
    const request =
        "GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n" ++
        "HEAD / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n";
    var reader = Io.Reader.fixed(request);
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    try handleConnection(&reader, &aw.writer);
    const out = aw.written();
    try std.testing.expect(std.mem.find(u8, out, "HTTP/1.1 200 OK\r\n") != null);
    try std.testing.expect(std.mem.find(u8, out, "content-length: 3\r\n") != null);
    try std.testing.expect(std.mem.find(u8, out, "\r\n\r\nok\n") != null);
    try std.testing.expect(std.mem.find(u8, out, "content-length: 16\r\n") != null);
    try std.testing.expect(std.mem.find(u8, out, "Zig HTTP server\n") == null);
    try std.testing.expect(std.mem.find(u8, out, "connection: close\r\n") != null);
}
