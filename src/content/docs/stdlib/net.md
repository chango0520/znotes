---
title: "std.Io.net：TCP 流、UDP 数据报与地址解析"
description: "掌握 Zig 新版网络接口：IpAddress 解析、TCP 服务端监听与客户端连接、UDP 无连接收发、消息边界差异与常见坑。"
---

## 1. 心智模型：先解析地址，再按模式打开 Socket

Zig 0.16+ 把旧的 `std.net` 收进了 `std.Io.net`。几个核心概念非常直观：

- **`IpAddress` 只是纯数据**：`IpAddress.parseIp4("127.0.0.1", port)` 不发网络包、不查 DNS，只校验字符串；域名解析用 `std.Io.net.IpAddress.resolve(io, host, port)` 或 `HostName.lookup`。
- **TCP 用 `listen` + `accept` / `connect`**：`listen` 返回 `Io.net.Server`，`accept` 和 `connect(.{ .mode = .stream })` 返回 `Io.net.Stream`，读写复用熟悉的 `stream.reader(io, &buf)` / `stream.writer(io, &buf)`。
- **UDP 用 `bind(.{ .mode = .dgram })`**：没有连接和 `accept`，每次 `send` 指定目标地址，每次 `receive` 同时拿回数据和发送方地址 `msg.from`。

> 端口传 `0` 会让操作系统分配空闲临时端口，之后从 `listener.socket.address.getPort()` 或 `socket.address` 读取真实端口——写本地单测最稳。

## 2. TCP 最小闭环：监听、连接与流式读写

```zig
const std = @import("std");
const Io = std.Io;

test "tcp loopback round trip" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const bind_addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try bind_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const EchoServer = struct {
        srv: *Io.net.Server,
        io: Io,
        failed: bool = false,

        fn run(self: *@This()) void {
            const stream = self.srv.accept(self.io) catch {
                self.failed = true;
                return;
            };
            defer stream.close(self.io);

            var rbuf: [256]u8 = undefined;
            var wbuf: [256]u8 = undefined;
            var sr = stream.reader(self.io, &rbuf);
            var sw = stream.writer(self.io, &wbuf);

            const line = (sr.interface.takeDelimiter('\n') catch {
                self.failed = true;
                return;
            }) orelse return;

            sw.interface.print("echo:{s}\n", .{line}) catch {
                self.failed = true;
                return;
            };
            sw.interface.flush() catch {
                self.failed = true;
            };
        }
    };

    var srv_ctx: EchoServer = .{ .srv = &server, .io = io };
    const th = try std.Thread.spawn(.{}, EchoServer.run, .{&srv_ctx});

    const target = try Io.net.IpAddress.parseIp4("127.0.0.1", port);
    const client = try target.connect(io, .{ .mode = .stream });
    defer client.close(io);

    var rbuf: [256]u8 = undefined;
    var wbuf: [256]u8 = undefined;
    var cr = client.reader(io, &rbuf);
    var cw = client.writer(io, &wbuf);

    try cw.interface.writeAll("ping\n");
    try cw.interface.flush();

    const reply = (try cr.interface.takeDelimiter('\n')).?;
    const owned = try gpa.dupe(u8, reply);
    defer gpa.free(owned);

    th.join();
    try std.testing.expect(!srv_ctx.failed);
    try std.testing.expectEqualStrings("echo:ping", owned);
}
```

TCP 是**字节流，没有消息边界**：你连续发两次 10 字节，对方可能一次读到 20 字节，也可能分 3 次读到。上面靠换行符 `\n` 划界；二进制协议常用“定长头 + 长度字段”（见 [二进制协议与内存布局](/advanced/binary-layout/)）。

## 3. UDP 最小闭环：无连接数据报

UDP 保留消息边界（两次 `send` 对应两次 `receive`），但**不保证送达、不保证顺序**。本地收发甚至不需要多线程，内核会暂存到达的数据报：

```zig
test "udp loopback datagram round trip" {
    const io = std.testing.io;

    const any_port = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    const receiver = try any_port.bind(io, .{ .mode = .dgram });
    defer receiver.close(io);
    const sender = try any_port.bind(io, .{ .mode = .dgram });
    defer sender.close(io);

    // receiver.address 已记录 OS 分配的临时端口
    try sender.send(io, &receiver.address, "hello udp");

    var recv_buf: [256]u8 = undefined;
    const msg = try receiver.receive(io, &recv_buf);
    try std.testing.expectEqualStrings("hello udp", msg.data);

    // 无需连接或 accept，直接按 msg.from 回包
    try receiver.send(io, &msg.from, "pong");

    var reply_buf: [256]u8 = undefined;
    const reply = try sender.receive(io, &reply_buf);
    try std.testing.expectEqualStrings("pong", reply.data);
}
```

> UDP 接收缓冲放不下单个数据报时，内核会截断（可通过 `msg.flags.trunc` 检查）；需要超时防永久阻塞时用 `receiveTimeout`。

## 4. TCP vs UDP 怎么选

| 维度 | TCP（`.mode = .stream`） | UDP（`.mode = .dgram`） |
| --- | --- | --- |
| 连接语义 | 面向连接，可靠有序 | 无连接，可能丢包/乱序 |
| 消息边界 | 无（需自己分帧，如 `\n` 或长度前缀） | 有（一次 `send` 对应一次 `receive`） |
| 服务端 API | `addr.listen` → `server.accept` | `addr.bind` → `socket.receive` |
| 典型场景 | HTTP、RPC、文件传输、代理 | DNS、监控指标、游戏状态、局域网发现 |

## 5. 踩坑预警

1. **写了数据忘了 `flush()`**：`stream.writer(io, &buf)` 带用户态缓冲，不 `flush()` 对方会一直傻等。
2. **把 TCP 当消息包用**：依赖“发一次收一次”在本地回环可能凑巧通过，一上公网就粘包或拆包。
3. **忘了 `defer stream.close(io)` / `defer server.deinit(io)`**：长时间运行的服务会耗尽文件描述符。
4. **单测硬编码端口**：并发跑测试容易撞 `AddressInUse`，一律绑定 `127.0.0.1:0` 再读实际端口。
5. **想看完整的并发服务端分层**：见 [TCP Echo 服务](/projects/tcp-echo/) 与 [生产化 HTTP 服务器](/projects/http-server-prod/)。
