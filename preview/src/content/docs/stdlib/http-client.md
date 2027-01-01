---
title: "std.http.Client：发请求、sendBodyComplete 与流式读响应"
description: "掌握 Zig 标准库 HTTP 客户端：一次性 fetch、可控的 request/sendBodyComplete/receiveHead、自定义请求头、响应体上限与连接复用坑。"
---

## 1. 初始化：`std.http.Client` 是有状态的连接池

`std.http.Client` 内部维护分配器、I/O 句柄和连接池，退出前必须 `defer client.deinit()`：

```zig
const std = @import("std");
const Io = std.Io;
const http = std.http;

var client: http.Client = .{ .allocator = gpa, .io = io };
defer client.deinit();
```

## 2. 最简 GET：`client.fetch`

只是拉一个 URL 的响应体时，直接用 `client.fetch` 对接 `Io.Writer.Allocating`：

```zig
var body_aw: Io.Writer.Allocating = .init(gpa);
defer body_aw.deinit();

const res = try client.fetch(.{
    .location = .{ .url = url },
    .keep_alive = false, // 对接单次连接测试服务时必须关掉复用
    .response_writer = &body_aw.writer,
});
// 非 2xx 状态码不会报错，必须自己检查 res.status
try std.testing.expectEqual(http.Status.ok, res.status);
try std.testing.expectEqualStrings("ok\n", body_aw.written());
```

## 3. 完全控制：`request` → `sendBodyComplete` → `receiveHead`

发 `POST` JSON、带自定义请求头、或者想流式读响应（比如 SSE / 大文件下载）时，走底层 `request` 流程：

```zig
const uri = try std.Uri.parse(url);
var req = try client.request(.POST, uri, .{
    .keep_alive = false,
    .extra_headers = &.{
        .{ .name = "content-type", .value = "application/json" },
        .{ .name = "authorization", .value = "Bearer demo-token" },
    },
});
defer req.deinit();

var payload = "{\"msg\":\"hello\"}".*; // sendBodyComplete 接收 []u8（非 []const u8）
try req.sendBodyComplete(&payload);

var redirect_buf: [1024]u8 = undefined;
var res = try req.receiveHead(&redirect_buf);
try std.testing.expectEqual(http.Status.ok, res.head.status);

var transfer_buf: [4096]u8 = undefined;
const reader = res.reader(&transfer_buf);
const body = try reader.allocRemaining(gpa, .limited(64 * 1024));
defer gpa.free(body);
```

- `redirect_buf` 用来在发生 `301`/`302` 重定向时暂存新 URL（太小会报重定向缓冲不足）；
- `res.reader(&transfer_buf)` 会自动处理 `Content-Length` 和分块传输（`chunked`），你只管像普通 `*Io.Reader` 一样读（例如 `allocRemaining` 或按行 `takeDelimiter`）。

## 4. 本地 Mock Server 端到端测试

单测里不要依赖公网：在 `127.0.0.1:0` 起一个只接收两次请求的 `std.http.Server`，就能同时验证 `fetch` GET 和 `request` POST（完整可运行代码见仓库 `examples/src/http_client.zig`）：

```zig
// 核心思路：线程里 accept → std.http.Server.init → receiveHead → respond
var http_srv = http.Server.init(&sr.interface, &sw.interface);
var req = try http_srv.receiveHead();
try req.respond("ok\n", .{ .keep_alive = false });
```

## 5. 踩坑与边界

1. **非 2xx 状态码不会触发 `try` 报错**：`401`、`404`、`500` 对 HTTP 客户端来说都是“成功收到响应”，必须显式检查 `res.status` / `res.head.status`。
2. **`keep_alive` 让固定次数 Mock 服务挂死**：`fetch` 默认可能复用连接；联调只 `accept` 固定次数的测试线程时务必传 `.keep_alive = false`。
3. **响应体不设上限**：用 `reader.allocRemaining(gpa, .limited(N))` 封顶，避免被异常响应打爆内存。
4. **明文 HTTP 别带密钥**：发往非回环地址（非 `127.0.0.1` / `localhost` / `::1`）且带 `Authorization` 头时，务必强制 `https://`（参考 [Mini-Pi（二）](/projects/mini-pi-sse/)）。
5. **没有内置单请求超时**：上游挂起时请求可能一直等待；生产调用需在传输层或外围加取消/超时控制。
