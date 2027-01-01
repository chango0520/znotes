---
title: "生产化 HTTP 服务器：超时、背压、静态文件安全与优雅关闭"
description: "固定线程池 + 有界队列 503 背压、watchdog 读/写超时、防穿越与 dotfile 拦截的静态文件、真正不挂死的优雅关闭，完整代码在 examples 并有真实端口 e2e 测试。"
---

> 完整可编译代码见仓库 `examples/src/http_server_prod.zig`。
>
> **边界说明**：本文的「生产化」指过载、慢连接、路径穿越、关机挂死这四类常见死法都有了对策；仍不含 TLS、限流、访问日志轮转、Range/ETag、HTTP/2，别直接裸奔公网。

## 1. 和「迷你 HTTP 服务器」有什么区别？

上一篇 [迷你 HTTP 服务器](/projects/http-server/) 只为了讲清一件事：**把 `std.http.Server` 放进 `*Io.Reader` / `*Io.Writer` 协议层，做到零端口单测**。这一篇把零件组装成一个能扛住真实客户端的服务：

| 维度 | 迷你 HTTP 服务器（入门） | 本篇 |
|---|---|---|
| 并发模型 | 一连接一线程 `spawn + detach` | 固定线程池 + 有界队列 `BoundedQueue` |
| 过载保护 | 无限制开线程 | `tryPush` 非阻塞拒收，回 `503` 且保证送达 |
| 超时 | 无，慢连接永久占线程 | watchdog 统一读头/空闲/写超时 |
| 配置 | 写死端口 | defaults → JSON → 环境变量，逐层范围校验 |
| 静态文件 | 无 | 先解码再校验、拒 dotfile、`resolve_beneath`、大小上限 |
| 内存 | 栈上小 buffer | 每连接 Arena，容量超阈值就 `free_all` |
| 关闭 | 无 | 关监听、断活跃连接、join 全部线程，不挂死 |
| 测试 | 协议层单测 | 真实随机端口 e2e（含慢连接、队列满、关机） |

核心解耦思想没变：配置与路径校验是纯函数，路由只看 method/target 和抽象 `Io.Dir`，socket 与线程只出现在服务器层。示例为了单文件可跑把它们放在一个文件里，段落注释标明了分层。

## 2. 超时：没有它，背压只是把 503 发给正常用户

先讲最容易漏的一根支柱。固定线程池 + 有界队列解决的是「别崩」，不解决「别被占死」：4 个 worker 时只要 4 条慢连接（发一半请求头就停住），所有正常用户就只剩 503，而且永不恢复。**没有读/写 deadline，就不能叫生产化。**

实现用一个 watchdog 线程 + 活跃连接登记表，统一覆盖读头超时、keep-alive 空闲超时、写超时：

```zig
const Active = struct {
    id: u64,
    stream: Io.net.Stream,
    deadline_ms: i64,
};

fn watchdogMain(self: *HttpServer) void {
    while (!self.stopping.load(.acquire)) {
        Io.sleep(self.io, .fromNanoseconds(25 * std.time.ns_per_ms), .awake) catch {};
        const now = nowMs(self.io);
        self.active_mutex.lockUncancelable(self.io);
        for (self.active.items) |a| {
            if (now >= a.deadline_ms) a.stream.shutdown(self.io, .both) catch {};
        }
        self.active_mutex.unlock(self.io);
    }
}
```

worker 在每个阶段开始前给自己的连接登记 deadline：

```zig
self.setDeadline(id, nowMs(self.io) + self.cfg.read_timeout_ms);
var req = server.receiveHead() catch |err| switch (err) {
    error.HttpHeadersOversize => { /* 回 431 */ },
    error.HttpHeadersInvalid => { /* 回 400 */ },
    else => return, // 连接关闭 / 被 watchdog 打断 / 截断
};
// ... 路由 ...
self.setDeadline(id, nowMs(self.io) + self.cfg.write_timeout_ms);
try req.respond(resp.body, .{ .status = resp.status, .extra_headers = headers });
```

到期后 `shutdown(.both)` 会让阻塞中的 `receiveHead`/`respond` 立刻以错误返回，worker 随即释放。测试里用 1 个 worker + 300ms 读超时验证：慢连接占住 worker 后，第二个正常请求必须在超时后拿到 200，而不是永远排队。

两个细节：

- 请求头上限就是 reader buffer 大小（示例 8192），超了 `receiveHead` 返回 `error.HttpHeadersOversize`，回 **431**；畸形请求回 **400**，而不是直接断连装死。
- `req.respond` 内部会 `discardBody`，所以 POST 带 body 回 405 后 keep-alive 不会因为残留 body 错位——但这依赖 std 行为，值得知道而不是想当然。

## 3. 配置校验：只查非零等于没查

`workers: 60000` 会试图起六万线程，`queue_cap` 天文数字直接 alloc 失败，`max_static_bytes` 接近 `usize` 上限等于没有封顶，`static_root: "/"` 等于把整个文件系统挂出去。所以校验查的是**范围**：

```zig
pub fn validate(cfg: ServerConfig) ConfigError!void {
    if (cfg.port == 0) return error.InvalidPort;
    if (cfg.workers == 0 or cfg.workers > 64) return error.InvalidWorkers;
    if (cfg.queue_cap == 0 or cfg.queue_cap > 4096) return error.InvalidQueueCap;
    if (cfg.max_static_bytes == 0 or cfg.max_static_bytes > 64 * 1024 * 1024)
        return error.InvalidMaxBytes;
    if (cfg.read_timeout_ms < 100 or cfg.read_timeout_ms > 60_000) return error.InvalidTimeout;
    if (cfg.write_timeout_ms < 100 or cfg.write_timeout_ms > 60_000) return error.InvalidTimeout;
    if (cfg.static_root.len == 0) return error.InvalidStaticRoot;
    if (std.mem.eql(u8, cfg.static_root, "/") or std.mem.eql(u8, cfg.static_root, "."))
        return error.InvalidStaticRoot;
    var it = std.mem.splitScalar(u8, cfg.static_root, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return error.InvalidStaticRoot;
    }
}
```

另外两个静默失败的坑：

- **未知字段不忽略**：`ignore_unknown_fields = true` 会让 `wokers` 这种拼写错误被悄悄吞掉，运维以为限流生效其实没有。示例用默认的严格模式，拼错直接报错。
- **配置文件不存在不静默用默认值**：`loadFromFile` 把 `error.FileNotFound` 抛给调用方；只有「没显式指定路径、用默认 config.json」时 main 才打一行日志后用默认值。路径写错 = 明确报错，而不是以默认端口裸奔。
- 环境变量层先解析到临时副本、校验通过再提交，避免半更新配置（同 [配置管理](/stdlib/config/) 的做法）。

## 4. 静态文件：先解码，再校验，拒 dotfile

路径校验的顺序不能反：**先百分号解码，再逐段校验**。只拒不解码虽然安全，但合法的 `%20`、中文文件名一律 404，是以功能残缺换安全；先解码后校验则两者兼得，`%2e%2e%2f` 也无处遁形：

```zig
pub fn safeRelativePath(arena: std.mem.Allocator, target: []const u8) !?[]const u8 {
    const end_q = std.mem.findScalar(u8, target, '?') orelse target.len;
    const clean = target[0..end_q]; // query 不参与路径
    if (clean.len == 0 or clean[0] != '/') return null;

    const decoded = try arena.dupe(u8, clean);
    // 手写严格解码:畸形 % 序列直接拒绝(std 的 percentDecode 不报错)
    // ... 解码循环见 examples ...
    const rel_full = decoded[0..w];
    if (std.mem.findScalar(u8, rel_full, 0) != null) return null; // 空字节
    if (std.mem.findScalar(u8, rel_full, '\\') != null) return null; // 反斜杠

    const is_dir = rel_full[rel_full.len - 1] == '/';
    const rel = std.mem.trim(u8, rel_full, "/");
    if (rel.len == 0) return "index.html";

    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |seg| {
        if (seg.len == 0) return null; // "//" 双斜杠
        if (seg[0] == '.') return null; // "."、".."、".env"、".git" 全拦
    }
    if (is_dir) return try std.mem.concat(arena, u8, &.{ rel, "/index.html" });
    return rel;
}
```

注意最后那条：只拦 `..` 时，`/.env`、`/.git/config` 畅通无阻——只要 static_root 配置稍有偏差，密钥和源码全暴露。**一切以 `.` 开头的段都拒**，这是生产静态服务的底线。

打开文件时再叠 `.resolve_beneath = true` 作为第二道：它在支持的平台上拦符号链接逃逸，但这是平台相关的额外保护，不能只靠它，词法校验才是第一道。响应侧的细节：

- 扩展名大小写不敏感（`.HTML` 也是 text/html）；
- 带 `x-content-type-options: nosniff`；
- `.svg` 同源直出带 `content-security-policy: default-src 'none'; sandbox`——nosniff 挡不住用户上传 SVG 的存储型 XSS，CSP 才挡；
- 整文件入内存并用 `.limited(max_static_bytes)` 封顶，超了回 413；目录路径映射 `index.html`，不存在回 404。

路由层还有两个小规矩：query string 不影响路由（`/health?x=1` 必须 200，健康检查常带参数），405 响应必须带 `Allow: GET, HEAD`（RFC 9110 的 MUST）。

## 5. 背压 503：要送达，也不能堵 accept

队列满时回 503 有两个隐形坑：

1. **RST 吞响应**：客户端已发出的请求数据还躺在接收缓冲里没读就 `close`，内核会发 RST，客户端常看到 connection reset 而不是 503。解法是先排空请求头再写响应。
2. **堵死 accept**：在 accept 线程里同步写+排空，慢客户端就能堵住分发。解法是拒收放到独立线程。

```zig
fn dispatch(self: *HttpServer, stream: Io.net.Stream) void {
    if (!self.stopping.load(.acquire) and self.queue.tryPush(stream)) return;
    const t = std.Thread.spawn(.{}, rejectMain, .{ self, stream }) catch {
        stream.close(self.io);
        return;
    };
    t.detach();
}

fn rejectMain(self: *HttpServer, stream: Io.net.Stream) void {
    defer stream.close(self.io);
    const id = self.register(stream, nowMs(self.io) + 500);
    defer self.unregister(id);
    // 先排空请求头(找 \r\n\r\n,watchdog 500ms 兜底),再写 503
    // ... 排空循环见 examples,注意用 fillMore 做单次底层读 ...
    self.setDeadline(id, nowMs(self.io) + 1000);
    var wbuf: [256]u8 = undefined;
    var sw = stream.writer(self.io, &wbuf);
    sw.interface.writeAll(service_unavailable_response) catch return;
    sw.interface.flush() catch return;
    stream.shutdown(self.io, .send) catch {};
}
```

排空时有个实测踩到的坑：`Io.Reader.readSliceShort` 会试图**填满整个 buffer** 才返回，拿它排空会一直阻塞到 watchdog 超时、把 socket shutdown 掉，503 就再也写不出去了。排空要用 `fillMore()`（单次底层读）+ `buffered()`。

accept 循环本身也要防自旋：fd 耗尽（EMFILE）时 `continue` 立刻重试是 100% CPU 空转 + 日志刷屏，恰好在被连接打爆时放大 DoS。示例对 accept 错误做指数退避（10ms → 1s），`ConnectionAborted` 直接继续，`SocketNotListening`（被 shutdown 唤醒）退出。

## 6. 优雅关闭：顺序对了才不挂死

只设标志 + 关队列 + join worker 是不够的：worker 若正阻塞在闲置 keep-alive 连接的 `receiveHead` 上，永远不醒，shutdown 无限等待。正确顺序：

```zig
pub fn shutdown(self: *HttpServer) void {
    if (self.stopping.swap(true, .acq_rel)) return;
    // 1. 监听 socket 包装成 Stream 调 shutdown，以打断阻塞中的 accept
    const listener_stream: Io.net.Stream = .{ .socket = self.listener.socket };
    listener_stream.shutdown(self.io, .both) catch {};
    // 2. 关队列,唤醒等任务的 worker
    self.queue.close();
    // 3. shutdown 所有活跃连接,唤醒阻塞在 receiveHead/respond 的 worker
    self.shutdownActive();
    // 4. join 全部线程（完整版单独记录已启动线程数，防部分 spawn 失败越界）
    if (self.accept_thread) |t| t.join();
    for (self.workers) |t| t.join();
    // 5. 排队中没被取走的连接统一关闭(不排空处理,否则每个都可能拖到超时)
    self.queue.drain(self.io, struct {
        fn close(io: Io, s: Io.net.Stream) void { s.close(io); }
    }.close);
    if (self.watchdog_thread) |t| t.join();
}
```

注意队列 `popOrClose` 在关闭后**立即返回 null、不排空**：排队连接由第 5 步统一关闭。逐个处理排队连接听起来更「优雅」，实际上每个都可能阻塞到读超时，关闭时间不可控。

测试专门覆盖了这个场景：keep-alive 连接拿到响应后不关（worker 阻塞在下一次 `receiveHead`），`shutdown()` 必须在 2 秒内返回。

每请求 Arena 也有个代价要讲清：`reset(.retain_capacity)` 会让一个大文件把 worker 的 arena 永久撑大。示例的策略是容量 ≤256KiB 就 retain 复用，超过就 `free_all`，把常驻内存封顶。

## 7. 端到端测试：真实端口，全部带 deadline

示例的测试全部走真实 socket（`127.0.0.1:0` 随机端口，CI 并行不撞），且每个等待都有 deadline 守卫——服务端有 bug 时测试**失败**而不是挂死 CI：

| 测试 | 覆盖 |
|---|---|
| config validation and strict loading | 范围校验、缺失文件报错、未知字段报错 |
| safeRelativePath decode-then-validate | %20/中文可达、dotfile/穿越/畸形编码拒绝 |
| e2e routes, static sandbox, errors | query 路由、index、dotfile 403 不泄露、svg CSP、405+Allow、400、431、`std.http.Client` 联调 |
| slow connection times out and frees worker | 慢连接超时后 worker 释放 |
| queue full returns 503 that reaches client | 队列满 503 完整送达（不是 RST） |
| graceful shutdown with idle keep-alive | 闲置 keep-alive 下 shutdown 不挂死 |

`std.http.Client.fetch` 联调时记得 `.keep_alive = false`，否则连接池复用会让固定 accept 次数的测试线程等不到下一个连接。

## 8. 已知限制

诚实清单，补齐前不要裸奔公网：

- **无 TLS**：明文 HTTP，前面要挂反向代理或自己接 TLS 库；
- **无 IP 级限流/连接数配额**：背压只保进程不崩，单 IP 仍可占满队列；
- **静态文件整文件入内存**：无 Range、无 ETag/缓存头，HEAD 也全量读；
- **无访问日志与指标**：只有 `std.log` 的零星告警；
- **信号处理未接**：main 阻塞在 accept 线程，真实服务应接 SIGINT/SIGTERM 后调 `shutdown()`；
- **拒收线程无上限**：极端连接洪泛下每条拒收起一个线程，生产版应给拒收也设配额。

## 9. 踩坑预警

1. **背压 ≠ 抗慢连接**：没有读/写 deadline，慢连接占死 worker 后 503 只会发给正常用户。
2. **503 要先排空再写**：未读数据 + close = RST，客户端收不到你的 503；排空别用 `readSliceShort`（填满 buffer 才返回）。
3. **先解码再校验**：顺序反了，要么编码穿越漏过去，要么合法文件名全 404；dotfile 段必须全拒。
4. **关闭要断活跃连接**：只关队列 join 不到阻塞在 `receiveHead` 的 worker。
5. **配置静默失败最危险**：未知字段、文件缺失、范围不校验，都是「以为生效其实没有」。
6. **accept 出错要退避**：fd 耗尽时自旋重试是给 DoS 添柴。
