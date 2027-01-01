---
title: "TCP Echo 服务：协议层与传输层解耦"
description: "写一个支持并发连接和 quit 退出的 TCP 回显服务器，并把协议逻辑从 socket 里拆出来直接用内存单测。"
---

## 1. 我们要做什么，怎么用？

我们要写一个经典的 **TCP Echo（回显）服务器**：监听本机某个端口（比如 `8080`），可以同时接待多个客户端。

客户端每发来一行文本，服务器就原样加个 `echo: ` 前缀发回去；如果客户端发来 `quit`，服务器就礼貌回一句 `bye` 并断开这个连接。

启动后，在另一个终端里用 `nc`（netcat）就能直接连上来体验：

```sh
$ nc 127.0.0.1 8080
hello
echo: hello
zig
echo: zig
quit
bye
```

## 2. 提前看一眼用到的标准库 API

之前的 [std.Io](/stdlib/io/) 章节重点讲了文件读写；本篇的网络原语细节见 [std.Io.net](/stdlib/net/)。

> 仓库内直接运行协议层与回环测试：`zig test examples/src/tcp_echo.zig`（原文按分文件结构拆解，示例文件中补了可测试入口胶水）。

| API | 专题参考 | 干什么用 |
|---|---|---|
| `takeDelimiter('\n')` / `print` / `flush` | [std.Io](/stdlib/io/) | 按行读取、格式化写入、刷出缓冲区 |
| `Io.Reader.fixed` / `Io.Writer.Allocating` | [minigrep](/projects/minigrep/) | 内存里的读写流，用来免端口单测协议逻辑 |
| `std.mem.trimEnd` / `std.mem.eql` | [std.mem](/stdlib/mem/) | 去掉行尾 `\r`、判断指令是不是 `quit` |
| `std.Thread.spawn` / `std.log` | [并发实战](/stdlib/concurrency/) / [错误与日志](/stdlib/errors-logging/) | 起后台线程处理单个连接、打日志 |
| `Io.net.IpAddress.parseIp4` | [std.Io.net](/stdlib/net/) | 把 `"127.0.0.1"` 和端口号解析成监听地址 |
| `addr.listen` / `server.accept` / `server.deinit` | [std.Io.net](/stdlib/net/) | 绑定监听端口、阻塞等待新客户端连入、关闭服务端 |
| `stream.reader` / `stream.writer` / `stream.close` | [std.Io.net](/stdlib/net/) | 把一个 TCP 连接包装成通用的 `Reader` / `Writer`，最后释放连接 |

你会发现设计非常统一：**文件有 `.reader/.writer`，TCP 连接也有 `.reader/.writer`**，接口都是 `*Io.Reader` 和 `*Io.Writer`。这正是我们要做解耦的底气！

## 3. 为什么要把协议层和传输层分开？

初学者写服务器最容易写出一个巨长的函数：`listen` → `while (accept)` → 读 socket → 判断字符串 → 拼回包。一旦你想测一下 `quit` 行为正不正确，或者 `\r\n` 换行符有没有处理好，就必须启动服务器、再开 `nc` 手动敲字。

拆成三层后，职责非常干净：

```
tcp-echo/
└── src/
    ├── main.zig       # 入口：读取端口配置，启动 runServer
    ├── server.zig     # 传输层：listen / accept / 线程调度 / stream.close
    └── protocol.zig   # 协议层：handleSession(*Io.Reader, *Io.Writer)
```

这样 **`protocol.zig` 压根不知道自己跑在网络上**——以后不管是换成 Unix Domain Socket、加上 TLS，还是改成异步调度，协议代码一行都不用改。

## 4. 协议层（`protocol.zig`）：只管怎么对话

协议层接收一对抽象的 `reader` 和 `writer`，逐行读消息并回包。这里有两个细节很实用：
- **`std.mem.trimEnd(u8, raw, "\r")`**：Windows 客户端或 `telnet` 发的换行是 `\r\n`，按 `\n` 切完尾巴会多一个 `\r`，顺手裁掉更兼容。
- **每次回包后立刻 `flush()`**：不像文件写入可以等攒满一大块再落盘，聊天/交互式协议必须马上把字节发出去，否则客户端会一直傻等。

```zig
const std = @import("std");
const Io = std.Io;

/// 协议层：只依赖 *Io.Reader / *Io.Writer，不依赖 socket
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
```

## 5. 传输层（`server.zig`）：只管连接和并发

传输层的工作很机械，但也最容易漏资源清理，重点看两处：
1. **`serveClient` 开头就写 `defer stream.close(io)`**：不管客户端是正常说 `quit`、突然拔网线，还是中间读写出错，函数退出时连接一定会关掉。
2. **线程创建失败也要手动 `stream.close(io)`**：如果 `std.Thread.spawn` 失败，`serveClient` 根本没机会运行，不在这里补一句 `close` 就会泄漏文件描述符。

```zig
/// 传输层：负责把 Stream 适配成 Reader / Writer，并保证 close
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
            // 线程创建失败时必须手动关 socket，否则泄漏文件描述符！
            stream.close(io);
            std.log.err("spawn failed: {t}", .{err});
            continue;
        };
        t.detach();
    }
}
```

另外，`.reuse_address = true` 也是开发服务器必加的选项：没有它的话，你刚 `Ctrl+C` 停掉程序马上重启，系统可能会因为 `TIME_WAIT` 状态报端口被占用。

## 6. 不用开端口，直接单测协议层

跟 `minigrep` 用的是完全一样的套路：喂一段包含 `\r\n`、`quit` 和“退出后不该再处理的消息”的假数据，一口气验完所有分支：

```zig
test "handleSession without real socket" {
    const raw = "hello\r\nzig\nquit\nignored\n";
    var r = Io.Reader.fixed(raw);
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();

    const n = try handleSession(&r, &aw.writer);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("echo: hello\necho: zig\nbye\n", aw.written());
}
```

## 7. 往生产级再走一步

这个示例为了聚焦解耦，采用了最直观的「一个连接一个线程」模型。真要放线上扛高并发，需要把 `std.Thread.spawn` 换成**固定大小线程池**或者异步 I/O 调度——但好消息是：**因为业务对话早已抽进了 `protocol.zig`，改并发模型时协议层一行代码都不用动。**

下一步可以继续看 [迷你 HTTP 服务器](/projects/http-server/)（把协议层换成 `std.http.Server`），以及 [生产化 HTTP 服务器](/projects/http-server-prod/)（补齐固定线程池、背压、超时与优雅关闭）。
