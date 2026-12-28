//! 对应文章: content/projects/http-server-prod.smd
//! 单文件完整实现:配置校验 + 有界队列背压 + 静态文件沙箱 +
//! 读/写超时(watchdog 打断)+ 优雅关闭。
//! 验证: zig test examples/src/http_server_prod.zig
//!
//! 「生产化」的边界:这仍是教学实现。没有 TLS、限流、访问日志轮转、
//! Range/ETag、HTTP/2;上线前这些都要另行补齐(见文章已知限制)。

const std = @import("std");
const Io = std.Io;
const http = std.http;
const path = Io.Dir.path;

// ---------------------------------------------------------------------------
// 配置:默认值 -> JSON 文件 -> 环境变量,每层合并后都过 validate()
// ---------------------------------------------------------------------------

pub const ServerConfig = struct {
    port: u16 = 8080,
    workers: u16 = 4,
    queue_cap: usize = 64,
    max_static_bytes: usize = 1024 * 1024,
    static_root: []const u8 = "public",
    read_timeout_ms: u32 = 5_000,
    write_timeout_ms: u32 = 5_000,
};

pub const ConfigError = error{
    InvalidPort,
    InvalidWorkers,
    InvalidQueueCap,
    InvalidMaxBytes,
    InvalidStaticRoot,
    InvalidTimeout,
};

/// 范围校验:只查「非零」不够——workers=60000 会试图起六万线程,
/// queue_cap 天文数字直接 alloc 失败,max_static_bytes 接近 usize 上限
/// 等于没有封顶,static_root="/" 等于把整个文件系统挂出去。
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

const PartialConfig = struct {
    port: ?u16 = null,
    workers: ?u16 = null,
    queue_cap: ?usize = null,
    max_static_bytes: ?usize = null,
    static_root: ?[]const u8 = null,
    read_timeout_ms: ?u32 = null,
    write_timeout_ms: ?u32 = null,
};

/// 严格版:文件不存在直接报错,不静默用默认值裸奔;
/// 未知字段也报错(ignore_unknown_fields=false 是默认),
/// 配置项拼写错误不会被悄悄吞掉。调用方若允许缺失,自己 catch
/// error.FileNotFound 并明确打日志(见 main)。
pub fn loadFromFile(
    arena: std.mem.Allocator,
    io: Io,
    dir: Io.Dir,
    file_path: []const u8,
    defaults: ServerConfig,
) !ServerConfig {
    const raw = dir.readFileAlloc(io, file_path, arena, .limited(64 * 1024)) catch |err| switch (err) {
        error.StreamTooLong => return error.ConfigTooLarge,
        else => return err,
    };
    // cfg.static_root 借用 arena 内的 JSON 字符串，因此不调用 parsed.deinit()
    const parsed = try std.json.parseFromSlice(PartialConfig, arena, raw, .{});
    var cfg = defaults;
    if (parsed.value.port) |v| cfg.port = v;
    if (parsed.value.workers) |v| cfg.workers = v;
    if (parsed.value.queue_cap) |v| cfg.queue_cap = v;
    if (parsed.value.max_static_bytes) |v| cfg.max_static_bytes = v;
    if (parsed.value.static_root) |v| cfg.static_root = v;
    if (parsed.value.read_timeout_ms) |v| cfg.read_timeout_ms = v;
    if (parsed.value.write_timeout_ms) |v| cfg.write_timeout_ms = v;
    try validate(cfg);
    return cfg;
}

pub fn applyEnv(cfg: *ServerConfig, environ: *const std.process.Environ.Map) !void {
    // 先解析到临时副本、校验通过再提交,避免半更新配置。
    var next = cfg.*;
    if (environ.get("APP_PORT")) |raw|
        next.port = std.fmt.parseUnsigned(u16, raw, 10) catch return error.InvalidPort;
    if (environ.get("APP_WORKERS")) |raw|
        next.workers = std.fmt.parseUnsigned(u16, raw, 10) catch return error.InvalidWorkers;
    try validate(next);
    cfg.* = next;
}

// ---------------------------------------------------------------------------
// 静态文件路径:先百分号解码,再逐段校验
// ---------------------------------------------------------------------------

/// 把请求 target 变成静态根目录下的相对路径;非法返回 null(外层回 403)。
/// 顺序不能反:必须先解码再校验,否则 %2e%2e%2f 这类编码穿越会漏过去;
/// 先解码也让合法的 %20、中文百分号文件名能正常访问。
/// 拒绝:空字节、反斜杠、空段、"."、"..",以及一切 dotfile 段
/// (.env / .git/config 等——只拦 ".." 时它们畅通无阻)。
/// "/" 和以 "/" 结尾的目录路径映射到该目录的 index.html。
pub fn safeRelativePath(arena: std.mem.Allocator, target: []const u8) !?[]const u8 {
    const end_q = std.mem.findScalar(u8, target, '?') orelse target.len;
    const clean = target[0..end_q];
    if (clean.len == 0 or clean[0] != '/') return null;

    const decoded = try arena.dupe(u8, clean);
    // 手写解码:std.Uri.percentDecodeInPlace 对非法 % 序列不报错,
    // 这里要严格拒绝畸形编码。
    var r: usize = 0;
    var w: usize = 0;
    while (r < decoded.len) {
        if (decoded[r] == '%') {
            if (r + 2 >= decoded.len) return null;
            const hi = std.fmt.charToDigit(decoded[r + 1], 16) catch return null;
            const lo = std.fmt.charToDigit(decoded[r + 2], 16) catch return null;
            decoded[w] = @intCast(hi * 16 + lo);
            r += 3;
        } else {
            decoded[w] = decoded[r];
            r += 1;
        }
        w += 1;
    }
    const rel_full = decoded[0..w];
    if (std.mem.findScalar(u8, rel_full, 0) != null) return null;
    if (std.mem.findScalar(u8, rel_full, '\\') != null) return null;

    // clean[0] == '/' 且百分比解码只缩短或等长，rel_full 必非空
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

pub fn mimeType(file_path: []const u8) []const u8 {
    const ext = path.extension(file_path);
    const eq = std.ascii.eqlIgnoreCase; // .HTML 和 .html 一样处理
    if (eq(ext, ".html") or eq(ext, ".htm")) return "text/html; charset=utf-8";
    if (eq(ext, ".css")) return "text/css; charset=utf-8";
    if (eq(ext, ".js")) return "application/javascript; charset=utf-8";
    if (eq(ext, ".json")) return "application/json; charset=utf-8";
    if (eq(ext, ".txt")) return "text/plain; charset=utf-8";
    if (eq(ext, ".svg")) return "image/svg+xml";
    if (eq(ext, ".png")) return "image/png";
    if (eq(ext, ".jpg") or eq(ext, ".jpeg")) return "image/jpeg";
    return "application/octet-stream";
}

// ---------------------------------------------------------------------------
// 有界队列:tryPush 非阻塞拒收(背压),close 后 pop 立即返回 null
// ---------------------------------------------------------------------------

pub fn BoundedQueue(comptime T: type) type {
    return struct {
        const Self = @This();

        io: Io,
        allocator: std.mem.Allocator,
        mutex: Io.Mutex = .init,
        not_empty: Io.Condition = .init,
        buf: []T,
        head: usize = 0,
        tail: usize = 0,
        len: usize = 0,
        closed: bool = false,

        pub fn init(io: Io, allocator: std.mem.Allocator, capacity: usize) !Self {
            if (capacity == 0) return error.InvalidCapacity;
            return .{ .io = io, .allocator = allocator, .buf = try allocator.alloc(T, capacity) };
        }

        pub fn deinit(self: *Self) void {
            self.allocator.free(self.buf);
            self.* = undefined;
        }

        pub fn tryPush(self: *Self, item: T) bool {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.closed or self.len == self.buf.len) return false;
            self.buf[self.tail] = item;
            self.tail = (self.tail + 1) % self.buf.len;
            self.len += 1;
            self.not_empty.signal(self.io);
            return true;
        }

        /// 关闭后立即返回 null,不再排空:排队中的连接由 shutdown
        /// 统一关闭,否则每个排队连接都可能把关闭拖到超时。
        pub fn popOrClose(self: *Self) ?T {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            while (self.len == 0 and !self.closed) {
                self.not_empty.waitUncancelable(self.io, &self.mutex);
            }
            if (self.closed) return null;
            const item = self.buf[self.head];
            self.head = (self.head + 1) % self.buf.len;
            self.len -= 1;
            return item;
        }

        pub fn close(self: *Self) void {
            self.mutex.lockUncancelable(self.io);
            self.closed = true;
            self.not_empty.broadcast(self.io);
            self.mutex.unlock(self.io);
        }

        /// shutdown 时调用:取出所有剩余元素逐个交给 f 处理(如关闭)。
        pub fn drain(self: *Self, ctx: anytype, comptime f: fn (@TypeOf(ctx), T) void) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            while (self.len > 0) {
                const item = self.buf[self.head];
                self.head = (self.head + 1) % self.buf.len;
                self.len -= 1;
                f(ctx, item);
            }
        }
    };
}

// ---------------------------------------------------------------------------
// 路由:query 不影响匹配,405 带 Allow,静态文件双保险
// ---------------------------------------------------------------------------

pub const Response = struct {
    status: http.Status = .ok,
    body: []const u8,
    content_type: []const u8 = "text/plain; charset=utf-8",
    allow: bool = false, // 405 时输出 Allow: GET, HEAD
    svg_csp: bool = false, // .svg 同源直出时加 CSP,防存储型 XSS
};

pub fn routeRequest(
    arena: std.mem.Allocator,
    io: Io,
    static_dir: Io.Dir,
    cfg: ServerConfig,
    method: http.Method,
    target: []const u8,
) Response {
    if (method != .GET and method != .HEAD) {
        return .{ .status = .method_not_allowed, .body = "method not allowed\n", .allow = true };
    }
    const path_part = target[0 .. std.mem.findScalar(u8, target, '?') orelse target.len];
    if (std.mem.eql(u8, path_part, "/health")) {
        return .{ .body = "ok\n" };
    }

    const rel = (safeRelativePath(arena, target) catch
        return .{ .status = .internal_server_error, .body = "oom\n" }) orelse
        return .{ .status = .forbidden, .body = "forbidden\n" };

    // resolve_beneath 是平台相关的额外保护(符号链接逃逸在支持的
    // 平台上被拦);词法校验是第一道,不能只靠它。
    const file = static_dir.openFile(io, rel, .{ .resolve_beneath = true }) catch |err| switch (err) {
        error.FileNotFound, error.IsDir => return .{ .status = .not_found, .body = "not found\n" },
        error.AccessDenied => return .{ .status = .forbidden, .body = "forbidden\n" },
        else => return .{ .status = .internal_server_error, .body = "read failed\n" },
    };
    defer file.close(io);

    var rbuf: [4096]u8 = undefined;
    var fr = file.reader(io, &rbuf);
    const body = fr.interface.allocRemaining(arena, .limited(cfg.max_static_bytes)) catch |err| switch (err) {
        error.StreamTooLong => return .{ .status = .payload_too_large, .body = "file too large\n" },
        else => return .{ .status = .internal_server_error, .body = "read failed\n" },
    };
    const mime = mimeType(rel);
    return .{
        .body = body,
        .content_type = mime,
        .svg_csp = std.mem.eql(u8, mime, "image/svg+xml"),
    };
}

// ---------------------------------------------------------------------------
// 服务器:线程池 + watchdog 超时 + 优雅关闭
// ---------------------------------------------------------------------------

fn nowMs(io: Io) i64 {
    return @intCast(@divTrunc(Io.Timestamp.now(io, .awake).nanoseconds, std.time.ns_per_ms));
}

const Active = struct {
    id: u64,
    stream: Io.net.Stream,
    deadline_ms: i64,
};

pub const HttpServer = struct {
    gpa: std.mem.Allocator,
    io: Io,
    cfg: ServerConfig,
    static_dir: Io.Dir,
    listener: Io.net.Server,
    queue: BoundedQueue(Io.net.Stream),
    workers: []std.Thread = &.{},
    workers_spawned: usize = 0, // 单独记录已启动线程数，防部分 spawn 失败时 join 未初始化槽位或 free 错长度
    accept_thread: ?std.Thread = null,
    watchdog_thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    // 活跃连接登记表:watchdog 靠它找超时的连接并 shutdown 打断阻塞读写。
    active_mutex: Io.Mutex = .init,
    active: std.ArrayList(Active) = .empty,
    next_id: u64 = 1,

    pub fn init(
        gpa: std.mem.Allocator,
        io: Io,
        cfg: ServerConfig,
        static_dir: Io.Dir,
        addr: Io.net.IpAddress,
    ) !*HttpServer {
        try validate(cfg);
        const self = try gpa.create(HttpServer);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .cfg = cfg,
            .static_dir = static_dir,
            .listener = try addr.listen(io, .{ .reuse_address = true }),
            .queue = try BoundedQueue(Io.net.Stream).init(io, gpa, cfg.queue_cap),
        };
        return self;
    }

    pub fn port(self: *HttpServer) u16 {
        return self.listener.socket.address.getPort();
    }

    pub fn start(self: *HttpServer) !void {
        self.workers = try self.gpa.alloc(std.Thread, self.cfg.workers);
        errdefer self.shutdown();
        for (self.workers) |*t| {
            t.* = try std.Thread.spawn(.{}, workerMain, .{self});
            self.workers_spawned += 1;
        }
        self.watchdog_thread = try std.Thread.spawn(.{}, watchdogMain, .{self});
        self.accept_thread = try std.Thread.spawn(.{}, acceptMain, .{self});
    }

    /// 优雅关闭顺序:
    /// 1. stopping=true,shutdown 监听 socket 唤醒阻塞中的 accept;
    /// 2. queue.close() 唤醒等任务的 worker,排队连接随后统一关闭;
    /// 3. shutdown 所有活跃连接,唤醒阻塞在 receiveHead/respond 的
    ///    worker(闲置 keep-alive 也不会挂死);
    /// 4. join 全部线程,watchdog 最后退出。
    pub fn shutdown(self: *HttpServer) void {
        if (self.stopping.swap(true, .acq_rel)) return;
        // 监听 socket 包装成 Stream 调 shutdown，以打断阻塞中的 accept
        const listener_stream: Io.net.Stream = .{ .socket = self.listener.socket };
        listener_stream.shutdown(self.io, .both) catch {};
        self.queue.close();
        self.shutdownActive();
        if (self.accept_thread) |t| t.join();
        self.accept_thread = null;
        for (self.workers[0..self.workers_spawned]) |t| t.join();
        self.workers_spawned = 0;
        // worker 都退了,排队中没被取走的连接在这里关闭。
        self.queue.drain(self.io, struct {
            fn close(io: Io, s: Io.net.Stream) void {
                s.close(io);
            }
        }.close);
        if (self.watchdog_thread) |t| t.join();
        self.watchdog_thread = null;
    }

    pub fn deinit(self: *HttpServer) void {
        self.shutdown();
        self.listener.deinit(self.io);
        self.queue.deinit();
        self.active.deinit(self.gpa);
        self.gpa.free(self.workers);
        self.gpa.destroy(self);
    }

    fn register(self: *HttpServer, stream: Io.net.Stream, deadline_ms: i64) u64 {
        self.active_mutex.lockUncancelable(self.io);
        defer self.active_mutex.unlock(self.io);
        const id = self.next_id;
        self.next_id += 1;
        // 极端 OOM 时退化为无 watchdog 登记，不中断主路径（生产版可预分配容量或返回错误）
        self.active.append(self.gpa, .{ .id = id, .stream = stream, .deadline_ms = deadline_ms }) catch {};
        return id;
    }

    fn setDeadline(self: *HttpServer, id: u64, deadline_ms: i64) void {
        self.active_mutex.lockUncancelable(self.io);
        defer self.active_mutex.unlock(self.io);
        for (self.active.items) |*a| {
            if (a.id == id) {
                a.deadline_ms = deadline_ms;
                return;
            }
        }
    }

    fn unregister(self: *HttpServer, id: u64) void {
        self.active_mutex.lockUncancelable(self.io);
        defer self.active_mutex.unlock(self.io);
        for (self.active.items, 0..) |a, i| {
            if (a.id == id) {
                _ = self.active.swapRemove(i);
                return;
            }
        }
    }

    fn shutdownActive(self: *HttpServer) void {
        self.active_mutex.lockUncancelable(self.io);
        defer self.active_mutex.unlock(self.io);
        for (self.active.items) |a| a.stream.shutdown(self.io, .both) catch {};
    }

    /// watchdog:每 25ms 扫一遍登记表,到期连接 shutdown(.both)。
    /// 这是读头超时、空闲超时、写超时的统一实现——阻塞中的
    /// receiveHead/respond 会立刻以错误返回,worker 随即释放。
    /// 没有它,慢连接(发一半请求头就停)能永久占死 worker,
    /// 背压队列再大也只是把 503 发给正常用户。
    fn watchdogMain(self: *HttpServer) void {
        while (!self.stopping.load(.acquire)) {
            Io.sleep(self.io, .fromNanoseconds(25 * std.time.ns_per_ms), .awake) catch {};
            const now = nowMs(self.io);
            self.active_mutex.lockUncancelable(self.io);
            for (self.active.items) |a| {
                // 在连接被 unregister 前重复 shutdown 是幂等的
                if (now >= a.deadline_ms) a.stream.shutdown(self.io, .both) catch {};
            }
            self.active_mutex.unlock(self.io);
        }
    }

    fn acceptMain(self: *HttpServer) void {
        var backoff_ms: u64 = 10;
        while (!self.stopping.load(.acquire)) {
            const stream = self.listener.accept(self.io) catch |err| switch (err) {
                error.SocketNotListening => return, // shutdown 唤醒
                error.ConnectionAborted => continue,
                else => {
                    // fd 耗尽等错误:退避,不能 continue 自旋刷 CPU+日志。
                    if (self.stopping.load(.acquire)) return;
                    std.log.warn("accept failed: {t}, backing off {d}ms", .{ err, backoff_ms });
                    Io.sleep(self.io, .fromNanoseconds(@intCast(backoff_ms * std.time.ns_per_ms)), .awake) catch {};
                    backoff_ms = @min(backoff_ms * 2, 1000);
                    continue;
                },
            };
            backoff_ms = 10;
            self.dispatch(stream);
        }
    }

    fn dispatch(self: *HttpServer, stream: Io.net.Stream) void {
        if (!self.stopping.load(.acquire) and self.queue.tryPush(stream)) return;
        // 队列满/停机:503 拒收。写响应+排空放到独立线程,
        // accept 循环不被慢客户端堵死。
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

        // 先排空客户端已发出的请求头再回 503:接收缓冲里有未读数据
        // 就 close,内核会发 RST,客户端常看到 connection reset 而
        // 不是 503。排空有 watchdog deadline 兜底(500ms),
        // 客户端什么都不发也不会卡住这个线程。
        var rbuf: [4096]u8 = undefined;
        var sr = stream.reader(self.io, &rbuf);
        var drained: usize = 0;
        var tail: [4]u8 = .{ 0, 0, 0, 0 };
        drain: while (drained < 16 * 1024) {
            // fillMore 只做一次底层读;readSliceShort 会试图填满
            // 整个 buffer,拿它排空会一直阻塞到超时。
            sr.interface.fillMore() catch break;
            const chunk = sr.interface.buffered();
            if (chunk.len == 0) break;
            drained += chunk.len;
            for (chunk) |b| {
                tail = .{ tail[1], tail[2], tail[3], b };
                if (std.mem.eql(u8, &tail, "\r\n\r\n")) break :drain;
            }
            sr.interface.toss(chunk.len);
        }
        // 给写 503 单独留 1s 预算，与前面的 500ms 排空预算分开
        self.setDeadline(id, nowMs(self.io) + 1000);
        var wbuf: [256]u8 = undefined;
        var sw = stream.writer(self.io, &wbuf);
        sw.interface.writeAll(service_unavailable_response) catch return;
        sw.interface.flush() catch return;
        stream.shutdown(self.io, .send) catch {};
    }

    fn workerMain(self: *HttpServer) void {
        while (self.queue.popOrClose()) |stream| {
            const id = self.register(stream, nowMs(self.io) + self.cfg.read_timeout_ms);
            self.handleConnection(stream, id);
            self.unregister(id);
            stream.close(self.io);
        }
    }

    fn handleConnection(self: *HttpServer, stream: Io.net.Stream, id: u64) void {
        var rbuf: [8192]u8 = undefined; // 请求头上限:超了回 431
        var wbuf: [8192]u8 = undefined;
        var sr = stream.reader(self.io, &rbuf);
        var sw = stream.writer(self.io, &wbuf);
        var server = http.Server.init(&sr.interface, &sw.interface);

        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();

        while (!self.stopping.load(.acquire)) {
            // 每请求重置 arena:容量小就 retain 复用,涨过 256KiB
            // 就 free_all,避免一个大文件让 worker 永久保留大块内存。
            defer {
                if (arena.queryCapacity() > 256 * 1024) {
                    _ = arena.reset(.free_all);
                } else {
                    _ = arena.reset(.retain_capacity);
                }
            }

            self.setDeadline(id, nowMs(self.io) + self.cfg.read_timeout_ms);
            var req = server.receiveHead() catch |err| switch (err) {
                error.HttpHeadersOversize => {
                    writeRaw(&sw.interface, "HTTP/1.1 431 Request Header Fields Too Large\r\ncontent-length: 0\r\nconnection: close\r\n\r\n");
                    return;
                },
                error.HttpHeadersInvalid => {
                    writeRaw(&sw.interface, "HTTP/1.1 400 Bad Request\r\ncontent-length: 0\r\nconnection: close\r\n\r\n");
                    return;
                },
                else => return, // 连接关闭/超时被 watchdog 打断/截断
            };

            const resp = routeRequest(arena.allocator(), self.io, self.static_dir, self.cfg, req.head.method, req.head.target);

            var headers_buf: [4]http.Header = undefined;
            var hn: usize = 0;
            headers_buf[hn] = .{ .name = "content-type", .value = resp.content_type };
            hn += 1;
            headers_buf[hn] = .{ .name = "x-content-type-options", .value = "nosniff" };
            hn += 1;
            if (resp.allow) {
                headers_buf[hn] = .{ .name = "allow", .value = "GET, HEAD" };
                hn += 1;
            }
            if (resp.svg_csp) {
                headers_buf[hn] = .{ .name = "content-security-policy", .value = "default-src 'none'; sandbox" };
                hn += 1;
            }

            self.setDeadline(id, nowMs(self.io) + self.cfg.write_timeout_ms);
            // respond 内部会 discardBody:POST 带 body 回 405 后,
            // keep-alive 不会因为残留 body 错位。
            req.respond(resp.body, .{
                .status = resp.status,
                .extra_headers = headers_buf[0..hn],
            }) catch return;

            if (!req.head.keep_alive) return;
        }
    }
};

fn writeRaw(writer: *Io.Writer, bytes: []const u8) void {
    writer.writeAll(bytes) catch {};
    writer.flush() catch {};
}

pub const service_unavailable_response =
    "HTTP/1.1 503 Service Unavailable\r\n" ++
    "content-type: text/plain; charset=utf-8\r\n" ++
    "content-length: 12\r\n" ++
    "connection: close\r\n\r\n" ++
    "server busy\n";

// ---------------------------------------------------------------------------
// 入口:配置 defaults -> config.json(缺失明确日志) -> 环境变量
// ---------------------------------------------------------------------------

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var cfg: ServerConfig = .{};
    const config_path = if (args.len >= 2) args[1] else "config.json";
    cfg = loadFromFile(arena, io, Io.Dir.cwd(), config_path, cfg) catch |err| switch (err) {
        error.FileNotFound => blk: {
            if (args.len >= 2) return err; // 显式指定的配置不存在:报错,不裸奔
            std.log.info("no {s}, using defaults", .{config_path});
            break :blk cfg;
        },
        else => return err,
    };
    try applyEnv(&cfg, init.environ_map);
    try validate(cfg);

    const static_dir = try Io.Dir.cwd().openDir(io, cfg.static_root, .{});
    defer static_dir.close(io);

    const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", cfg.port);
    var server = try HttpServer.init(init.gpa, io, cfg, static_dir, addr);
    defer server.deinit();
    try server.start();
    std.log.info("listening on http://127.0.0.1:{d} (workers={d}, queue={d})", .{ server.port(), cfg.workers, cfg.queue_cap });

    // 教学版:阻塞在 accept 线程上;真实服务应接 SIGINT/SIGTERM
    // 后调用 server.shutdown()。
    if (server.accept_thread) |t| t.join();
}

// ---------------------------------------------------------------------------
// 测试:真实端口 e2e,所有等待带 deadline,绝不挂死 CI
// ---------------------------------------------------------------------------

const testing = std.testing;

fn testConfig() ServerConfig {
    return .{
        .port = 18080, // validate 要求非零;实际监听用随机端口
        .workers = 2,
        .queue_cap = 4,
        .max_static_bytes = 64 * 1024,
        .static_root = "public",
        .read_timeout_ms = 2000,
        .write_timeout_ms = 2000,
    };
}

fn startTestServer(gpa: std.mem.Allocator, io: Io, cfg: ServerConfig, dir: Io.Dir) !*HttpServer {
    const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try HttpServer.init(gpa, io, cfg, dir, addr);
    errdefer server.deinit();
    try server.start();
    return server;
}

fn connect(io: Io, port: u16) !Io.net.Stream {
    const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", port);
    return addr.connect(io, .{ .mode = .stream });
}

/// 读到 EOF 为止;守卫线程在 deadline 后 shutdown 客户端 socket,
/// 服务端有 bug 时测试失败而不是挂死。
fn readAllDeadline(gpa: std.mem.Allocator, io: Io, stream: Io.net.Stream, timeout_ms: u64) ![]u8 {
    // done 为原子标志供守卫线程观察；超时后守卫会 shutdown socket，故忽略 streamRemaining 错误
    var done = std.atomic.Value(bool).init(false);
    const guard = try std.Thread.spawn(.{}, struct {
        fn run(io_: Io, s: Io.net.Stream, ms: u64, done_: *std.atomic.Value(bool)) void {
            var waited: u64 = 0;
            while (waited < ms and !done_.load(.acquire)) {
                Io.sleep(io_, .fromNanoseconds(25 * std.time.ns_per_ms), .awake) catch {};
                waited += 25;
            }
            if (!done_.load(.acquire)) s.shutdown(io_, .both) catch {};
        }
    }.run, .{ io, stream, timeout_ms, &done });
    defer {
        done.store(true, .release);
        guard.join();
    }

    var aw: Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    var rbuf: [4096]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    _ = sr.interface.streamRemaining(&aw.writer) catch {};
    return aw.toOwnedSlice();
}

fn rawRequest(gpa: std.mem.Allocator, io: Io, port: u16, request: []const u8) ![]u8 {
    const stream = try connect(io, port);
    defer stream.close(io);
    var wbuf: [1024]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    try sw.interface.writeAll(request);
    try sw.interface.flush();
    return readAllDeadline(gpa, io, stream, 4000);
}

fn expectStatus(resp: []const u8, status_line: []const u8) !void {
    try testing.expect(std.mem.startsWith(u8, resp, status_line));
}

test "config validation and strict loading" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var cfg = testConfig();
    cfg.workers = 60000;
    try testing.expectError(error.InvalidWorkers, validate(cfg));
    cfg = testConfig();
    cfg.queue_cap = 1_000_000;
    try testing.expectError(error.InvalidQueueCap, validate(cfg));
    cfg = testConfig();
    cfg.max_static_bytes = std.math.maxInt(usize);
    try testing.expectError(error.InvalidMaxBytes, validate(cfg));
    cfg = testConfig();
    cfg.static_root = "/";
    try testing.expectError(error.InvalidStaticRoot, validate(cfg));
    cfg = testConfig();
    cfg.static_root = "../etc";
    try testing.expectError(error.InvalidStaticRoot, validate(cfg));

    // 文件不存在:报错,不静默默认
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectError(error.FileNotFound, loadFromFile(arena, io, tmp.dir, "nope.json", testConfig()));
    // 未知字段(拼写错误):报错,不静默吞
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.json", .data = "{\"wokers\": 8}" });
    try testing.expectError(error.UnknownField, loadFromFile(arena, io, tmp.dir, "bad.json", testConfig()));
    // 合法文件
    try tmp.dir.writeFile(io, .{ .sub_path = "ok.json", .data = "{\"workers\": 8, \"read_timeout_ms\": 1000}" });
    const loaded = try loadFromFile(arena, io, tmp.dir, "ok.json", testConfig());
    try testing.expectEqual(@as(u16, 8), loaded.workers);
    try testing.expectEqual(@as(u32, 1000), loaded.read_timeout_ms);
}

test "safeRelativePath decode-then-validate" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings("index.html", (try safeRelativePath(arena, "/")).?);
    try testing.expectEqualStrings("sub/index.html", (try safeRelativePath(arena, "/sub/")).?);
    try testing.expectEqualStrings("a b.txt", (try safeRelativePath(arena, "/a%20b.txt?x=1")).?);
    try testing.expectEqualStrings("中文.txt", (try safeRelativePath(arena, "/%E4%B8%AD%E6%96%87.txt")).?);
    try testing.expectEqual(@as(?[]const u8, null), try safeRelativePath(arena, "/.env"));
    try testing.expectEqual(@as(?[]const u8, null), try safeRelativePath(arena, "/.git/config"));
    try testing.expectEqual(@as(?[]const u8, null), try safeRelativePath(arena, "/%2e%2e/etc/passwd"));
    try testing.expectEqual(@as(?[]const u8, null), try safeRelativePath(arena, "/..%2fetc"));
    try testing.expectEqual(@as(?[]const u8, null), try safeRelativePath(arena, "/a//b"));
    try testing.expectEqual(@as(?[]const u8, null), try safeRelativePath(arena, "/a%zz"));
    try testing.expectEqualStrings("text/html; charset=utf-8", mimeType("x.HTML"));
}

test "e2e routes, static sandbox, errors" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "index.html", .data = "<h1>hi</h1>\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "hello.txt", .data = "hello\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a b.txt", .data = "space\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "中文.txt", .data = "zh\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".env", .data = "SECRET=1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "logo.svg", .data = "<svg/>\n" });
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/index.html", .data = "sub\n" });

    var server = try startTestServer(gpa, io, testConfig(), tmp.dir);
    defer server.deinit();
    const port = server.port();

    // query 不影响路由
    var resp = try rawRequest(gpa, io, port, "GET /health?x=1 HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
    try expectStatus(resp, "HTTP/1.1 200");
    try testing.expect(std.mem.endsWith(u8, resp, "ok\n"));

    gpa.free(resp);
    resp = try rawRequest(gpa, io, port, "GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
    try testing.expect(std.mem.endsWith(u8, resp, "<h1>hi</h1>\n"));
    try testing.expect(std.mem.find(u8, resp, "x-content-type-options: nosniff") != null);

    gpa.free(resp);
    resp = try rawRequest(gpa, io, port, "GET /a%20b.txt HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
    try testing.expect(std.mem.endsWith(u8, resp, "space\n"));

    gpa.free(resp);
    resp = try rawRequest(gpa, io, port, "GET /%E4%B8%AD%E6%96%87.txt HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
    try testing.expect(std.mem.endsWith(u8, resp, "zh\n"));

    gpa.free(resp);
    resp = try rawRequest(gpa, io, port, "GET /sub/ HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
    try testing.expect(std.mem.endsWith(u8, resp, "sub\n"));

    // dotfile 与穿越:403,且不泄露内容
    gpa.free(resp);
    resp = try rawRequest(gpa, io, port, "GET /.env HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
    try expectStatus(resp, "HTTP/1.1 403");
    try testing.expect(std.mem.find(u8, resp, "SECRET") == null);

    gpa.free(resp);
    resp = try rawRequest(gpa, io, port, "GET /%2e%2e/%2e%2e/etc/passwd HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
    try expectStatus(resp, "HTTP/1.1 403");

    // svg 带 CSP
    gpa.free(resp);
    resp = try rawRequest(gpa, io, port, "GET /logo.svg HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
    try testing.expect(std.mem.find(u8, resp, "content-security-policy: default-src 'none'; sandbox") != null);

    // 405 + Allow,POST body 被消费
    gpa.free(resp);
    resp = try rawRequest(gpa, io, port, "POST /health HTTP/1.1\r\nHost: t\r\nContent-Length: 3\r\nConnection: close\r\n\r\nabc");
    try expectStatus(resp, "HTTP/1.1 405");
    try testing.expect(std.mem.find(u8, resp, "allow: GET, HEAD") != null);

    // 畸形请求 400
    gpa.free(resp);
    resp = try rawRequest(gpa, io, port, "GARBAGE\r\n\r\n");
    try expectStatus(resp, "HTTP/1.1 400");

    // 请求头过大 431
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(gpa);
    try big.appendSlice(gpa, "GET / HTTP/1.1\r\nHost: t\r\nX-Pad: ");
    try big.appendNTimes(gpa, 'a', 9000);
    try big.appendSlice(gpa, "\r\nConnection: close\r\n\r\n");
    gpa.free(resp);
    resp = try rawRequest(gpa, io, port, big.items);
    try expectStatus(resp, "HTTP/1.1 431");
    gpa.free(resp);

    // std.http.Client 真联调
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var url_buf: [128]u8 = undefined;
    const url = try std.mem.print(&url_buf, "http://127.0.0.1:{d}/health", .{port});
    var body_aw: Io.Writer.Allocating = .init(gpa);
    defer body_aw.deinit();
    const res = try client.fetch(.{ .location = .{ .url = url }, .keep_alive = false, .response_writer = &body_aw.writer });
    try testing.expectEqual(http.Status.ok, res.status);
    try testing.expectEqualStrings("ok\n", body_aw.written());
}

test "slow connection times out and frees worker" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = testConfig();
    cfg.workers = 1;
    cfg.read_timeout_ms = 300;
    var server = try startTestServer(gpa, io, cfg, tmp.dir);
    defer server.deinit();
    const port = server.port();

    // 慢连接:发一半请求头就停,占住唯一 worker
    const slow = try connect(io, port);
    defer slow.close(io);
    var wbuf: [256]u8 = undefined;
    var sw = slow.writer(io, &wbuf);
    try sw.interface.writeAll("GET /health HTTP/1.1\r\nHost: t\r\n");
    try sw.interface.flush();

    const t0 = nowMs(io);
    const resp = try rawRequest(gpa, io, port, "GET /health HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
    defer gpa.free(resp);
    const elapsed = nowMs(io) - t0;
    try expectStatus(resp, "HTTP/1.1 200");
    // 必须等慢连接超时(~300ms)后 worker 才释放,但不能等太久
    try testing.expect(elapsed < 3000);
}

test "queue full returns 503 that reaches client" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = testConfig();
    cfg.workers = 1;
    cfg.queue_cap = 1;
    cfg.read_timeout_ms = 5000;
    var server = try startTestServer(gpa, io, cfg, tmp.dir);
    defer server.deinit();
    const port = server.port();

    // c1 占 worker(半截请求),c2 占队列
    const c1 = try connect(io, port);
    defer c1.close(io);
    {
        var wbuf: [256]u8 = undefined;
        var sw = c1.writer(io, &wbuf);
        try sw.interface.writeAll("GET /health HTTP/1.1\r\nHost: t\r\n");
        try sw.interface.flush();
    }
    // 等 worker 真正取走 c1,否则 c2 可能先被拒收,测的就不是队列满
    Io.sleep(io, .fromNanoseconds(300 * std.time.ns_per_ms), .awake) catch {};
    const c2 = try connect(io, port);
    defer c2.close(io);
    {
        var wbuf: [256]u8 = undefined;
        var sw = c2.writer(io, &wbuf);
        try sw.interface.writeAll("GET /health HTTP/1.1\r\nHost: t\r\n");
        try sw.interface.flush();
    }
    Io.sleep(io, .fromNanoseconds(300 * std.time.ns_per_ms), .awake) catch {};

    // c3:队列满,应收到完整 503 而不是 RST
    const resp = try rawRequest(gpa, io, port, "GET /health HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
    defer gpa.free(resp);
    try expectStatus(resp, "HTTP/1.1 503");
    try testing.expect(std.mem.endsWith(u8, resp, "server busy\n"));
}

test "graceful shutdown with idle keep-alive does not hang" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var server = try startTestServer(gpa, io, testConfig(), tmp.dir);
    defer server.deinit();
    const port = server.port();

    // keep-alive 连接:拿到响应后不关,worker 阻塞在下一次 receiveHead
    const stream = try connect(io, port);
    defer stream.close(io);
    var wbuf: [256]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    try sw.interface.writeAll("GET /health HTTP/1.1\r\nHost: t\r\n\r\n");
    try sw.interface.flush();
    var rbuf: [4096]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    const head = try sr.interface.takeDelimiterInclusive('\n');
    try testing.expect(std.mem.startsWith(u8, head, "HTTP/1.1 200"));
    Io.sleep(io, .fromNanoseconds(100 * std.time.ns_per_ms), .awake) catch {};

    const t0 = nowMs(io);
    server.shutdown();
    const elapsed = nowMs(io) - t0;
    try testing.expect(elapsed < 2000);
}
