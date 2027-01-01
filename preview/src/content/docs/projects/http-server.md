---
title: "迷你 HTTP 服务器：请求解析、路由与协议层单测"
description: "用 std.http.Server 处理 HTTP/1.1 请求，拆出可内存单测的协议层，再接到真实 TCP 监听上。"
---

## 1. 我们要做什么，怎么用？

前面 `minigrep` 和 `tcp-echo` 已经把“核心逻辑只依赖 `*Io.Reader` / `*Io.Writer`”讲透了，这次把它用到 HTTP 上：写一个只支持 GET/HEAD 的迷你 HTTP/1.1 服务器，提供三个路由：

- `GET /` → `Zig HTTP server`
- `GET /health` → `ok`
- `GET /hello/<name>` → `hello, <name>`

编好后运行并测试：

```sh
zig build run -- 8080

curl -i http://127.0.0.1:8080/
curl -i http://127.0.0.1:8080/hello/zig
curl -I http://127.0.0.1:8080/health
```

预期看到类似响应：

```
HTTP/1.1 200 OK
content-length: 16
content-type: text/plain; charset=utf-8

Zig HTTP server
```

## 2. 提前看一眼标准库 API

| API | 是否讲过 | 干什么用 |
|---|---|---|
| `std.http.Server.init(reader, writer)` | **本篇新面孔** | 把抽象的 Reader/Writer 包装成 HTTP 服务端状态机 |
| `server.receiveHead()` | **本篇新面孔** | 读入并解析一个请求头，返回 `Request` |
| `request.respond(body, options)` | **本篇新面孔** | 发送完整响应（自动处理 `HEAD` 和 `content-length`） |
| `http.Status` / `http.Method` | **本篇新面孔** | 状态码和请求方法枚举 |
| `Io.net.IpAddress.parseIp4` / `addr.listen` | [TCP Echo](/projects/tcp-echo/) | 绑定本机 TCP 监听地址 |
| `server.accept(io)` / `stream.reader/writer` | [TCP Echo](/projects/tcp-echo/) | 接入连接并包装成通用读写流 |
| `std.http.Header` | **本篇新面孔** | 给 `respond` 传额外响应头 |

关键点：`std.http.Server` 只依赖 `*Io.Reader` 和 `*Io.Writer`，所以我们**不用自己解析请求行和请求头**，同时又能完全在内存里单测。

## 3. 还是老配方：协议层与传输层分开

```
http-server/
├── build.zig
└── src/
    ├── main.zig       # 入口：解析端口，调 runServer
    ├── server.zig     # 传输层：listen / accept / 线程 / close
    └── protocol.zig   # 协议层：route + handleConnection，零 socket 依赖
```

数据流非常直白：

1. `server.zig` 接受 TCP 连接，把 `stream` 包成 `Io.Reader` / `Io.Writer`；
2. `protocol.zig` 的 `handleConnection` 用这对抽象流跑 `std.http.Server`，逐请求路由；
3. 单元测试直接往 `handleConnection` 喂内存字符串，根本不用开端口。

## 4. 协议层：路由与响应（protocol.zig）

```zig
// src/protocol.zig
const std = @import("std");
const Io = std.Io;
const http = std.http;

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
```

几个设计细节：

- **`body_buf` 的生命周期**：`route` 返回的 `body` 可能指向这个栈缓冲区，必须在 `req.respond` 用它发送完之前一直有效；当前写法在同一个 `while` 迭代内完成发送，正好安全。
- **`HEAD` 自动处理**：`std.http.Server.Request.respond` 会在 `HEAD` 请求时自动省略 body，但仍发送正确的 `content-length`，所以路由层不用写特判。
- **keep-alive**：默认按 `req.head.keep_alive` 决定是否继续循环；固定输入流读完后 `receiveHead` 返回 `error.HttpConnectionClosing`，正常退出。
- **错误映射**：名太长时 `std.mem.print` 返回 `error.NoSpaceLeft`，这里显式映射成 `414 URI Too Long`。

## 5. 传输层与入口（server.zig / main.zig）

传输层和 TCP Echo 几乎一模一样，重点仍是资源释放：

```zig
// src/server.zig
const std = @import("std");
const Io = std.Io;
const protocol = @import("protocol.zig");

pub fn serveClient(io: Io, stream: Io.net.Stream) void {
    defer stream.close(io);

    // rbuf 大小决定请求头上限（超出会返回 HttpHeadersOversize）
    var rbuf: [4096]u8 = undefined;
    var wbuf: [4096]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    var sw = stream.writer(io, &wbuf);

    protocol.handleConnection(&sr.interface, &sw.interface) catch |err| {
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
```

入口只负责解析端口：

```zig
// src/main.zig
const std = @import("std");
const server = @import("server.zig");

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

    try server.runServer(io, port);
}
```

> `serveClient` 开头就 `defer stream.close(io)`；`std.Thread.spawn` 失败时也要手动关闭 `stream`，否则会泄漏文件描述符。等连接数上来后，再把“一连接一线程”换成 [并发篇](/stdlib/concurrency/) 里的固定线程池即可，`protocol.zig` 一行都不用改。

## 6. 不用开端口：协议层单测

测试同时覆盖路由分支、keep-alive 连续两个请求、以及 `HEAD` 不返回 body：

```zig
// 接 src/protocol.zig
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
```

运行：

```sh
zig test src/protocol.zig
```

不用绑定端口、不用开第二个终端，协议分支和响应格式就能全部验证。

## 7. 往生产级再走一步

这个版本为了突出解耦，刻意省掉了很多生产细节。真要上线前至少补上：

1. **线程池**：把 `Thread.spawn` 换成固定大小线程池，防止突发连接打爆线程数；
2. **超时与请求体限制**：读取 body、写入响应都要有大小和超时上限，避免慢连接占满资源；
3. **静态文件服务**：处理路径穿越、`..`、URL 解码、MIME 类型，并用 `resolve_beneath` 做额外兜底；
4. **优雅关闭**：监听 Ctrl+C/信号，停止 accept 并等待工作线程退出；
5. **更多协议能力**：POST/JSON、`std.http.Client` 发请求、HTTPS/HTTP2 等按需要再扩展。

但只要协议层继续保持“只依赖 `*Io.Reader` / `*Io.Writer`”，上面这些升级都不会破坏现有单测。这些生产化细节在下一篇 [生产化 HTTP 服务器](/projects/http-server-prod/) 里全部落地并配有真实端口端到端测试。
