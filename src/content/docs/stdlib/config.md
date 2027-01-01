---
title: "配置管理实战：默认值、JSON 与环境变量分层"
description: "用 PartialConfig 合并默认值与 JSON、用 std.process.Environ.Map 覆盖环境变量，做到语义校验与失败不半更新。"
---

## 1. 四层配置优先级

CLI 和服务端程序推荐固定成这 4 层（后面覆盖前面）：

1. **代码默认值**：不依赖任何外部文件也能启动；
2. **配置文件（JSON）**：只覆盖文件中出现的字段；
3. **环境变量（`std.process.Environ.Map`）**：适合容器和部署注入；
4. **命令行参数（`init.minimal.args`）**：优先级最高，解析方式见 [minigrep](/projects/minigrep/)。

## 2. 合并默认值、JSON 文件与环境变量

核心技巧有两个：**用全 optional 的 `PartialConfig` 反序列化**（避免漏写字段被覆盖成零值），以及**环境变量先写临时副本、校验通过再整体提交**（避免非法值造成半更新）：

```zig
const std = @import("std");
const Io = std.Io;

pub const Config = struct {
    port: u16 = 8080,
    debug: bool = false,
    workers: u16 = 4,
};

// 反序列化用全 optional 结构体，区分“JSON 没写”和“写了值”。
// 注：区分不了“没写”和“显式写 null”；真要区分需先解析为 std.json.Value（见 std.json 篇）。
const PartialConfig = struct {
    port: ?u16 = null,
    debug: ?bool = null,
    workers: ?u16 = null,
};

pub const ConfigError = error{
    InvalidPort,
    InvalidBool,
    InvalidWorkers,
    ConfigTooLarge,
};

// 语义校验：能解析不等于合法。port=0 会随机选端口、workers=0 会让线程池报错。
fn validate(cfg: Config) ConfigError!void {
    if (cfg.port == 0) return error.InvalidPort;
    if (cfg.workers == 0) return error.InvalidWorkers;
}

fn parseBool(raw: []const u8) ?bool {
    if (std.ascii.eqlIgnoreCase(raw, "1") or std.ascii.eqlIgnoreCase(raw, "true")) return true;
    if (std.ascii.eqlIgnoreCase(raw, "0") or std.ascii.eqlIgnoreCase(raw, "false")) return false;
    return null;
}

pub fn loadConfigFromFile(
    gpa: std.mem.Allocator,
    io: Io,
    dir: Io.Dir,
    file_path: []const u8,
    defaults: Config,
) !Config {
    const raw = dir.readFileAlloc(io, file_path, gpa, .limited(64 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return defaults,
        error.StreamTooLong => return error.ConfigTooLarge,
        else => return err,
    };
    defer gpa.free(raw);

    const parsed = try std.json.parseFromSlice(PartialConfig, gpa, raw, .{
        // 取舍：true 方便向前兼容，但拼写错误（如 "prot"）会被静默忽略；
        // 本地配置介意的话改成 false 直接报错。
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    var cfg = defaults;
    if (parsed.value.port) |v| cfg.port = v;
    if (parsed.value.debug) |v| cfg.debug = v;
    if (parsed.value.workers) |v| cfg.workers = v;
    try validate(cfg);
    return cfg;
}

pub fn applyEnv(cfg: *Config, environ: *const std.process.Environ.Map) ConfigError!void {
    // 先解析到临时副本、校验通过再提交，防止半更新状态
    var next = cfg.*;
    if (environ.get("APP_PORT")) |raw| {
        next.port = std.fmt.parseUnsigned(u16, raw, 10) catch return error.InvalidPort;
    }
    if (environ.get("APP_DEBUG")) |raw| {
        next.debug = parseBool(raw) orelse return error.InvalidBool;
    }
    if (environ.get("APP_WORKERS")) |raw| {
        next.workers = std.fmt.parseUnsigned(u16, raw, 10) catch return error.InvalidWorkers;
    }
    try validate(next);
    cfg.* = next;
}
```

## 3. 测试覆盖：缺失文件、局部覆盖、半更新防护与语义校验

```zig
test "config file defaults, json and env override" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const defaults: Config = .{ .workers = 6 };
    const missing = try loadConfigFromFile(gpa, io, tmp.dir, "missing.json", defaults);
    try std.testing.expectEqual(@as(u16, 8080), missing.port);
    try std.testing.expectEqual(false, missing.debug);
    try std.testing.expectEqual(@as(u16, 6), missing.workers);

    try tmp.dir.writeFile(io, .{
        .sub_path = "config.json",
        .data = "{\"port\":1990,\"debug\":true,\"unknown\":123}",
    });
    var cfg = try loadConfigFromFile(gpa, io, tmp.dir, "config.json", defaults);
    try std.testing.expectEqual(@as(u16, 1990), cfg.port);
    try std.testing.expectEqual(true, cfg.debug);
    try std.testing.expectEqual(@as(u16, 6), cfg.workers);

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("APP_PORT", "9000");
    try env.put("APP_DEBUG", "0");
    try env.put("APP_WORKERS", "8");
    try applyEnv(&cfg, &env);
    try std.testing.expectEqual(@as(u16, 9000), cfg.port);
    try std.testing.expectEqual(false, cfg.debug);
    try std.testing.expectEqual(@as(u16, 8), cfg.workers);

    // 非法输入与半更新防护
    try env.put("APP_WORKERS", "bad");
    try std.testing.expectError(error.InvalidWorkers, applyEnv(&cfg, &env));

    try env.put("APP_PORT", "1234");
    try env.put("APP_DEBUG", "maybe");
    try env.put("APP_WORKERS", "8");
    try std.testing.expectError(error.InvalidBool, applyEnv(&cfg, &env));
    try std.testing.expectEqual(@as(u16, 9000), cfg.port);

    // 语义校验：能解析但非法的值在配置层拦住
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.json", .data = "{\"port\":0}" });
    try std.testing.expectError(error.InvalidPort, loadConfigFromFile(gpa, io, tmp.dir, "bad.json", defaults));
    try tmp.dir.writeFile(io, .{ .sub_path = "bad2.json", .data = "{\"workers\":0}" });
    try std.testing.expectError(error.InvalidWorkers, loadConfigFromFile(gpa, io, tmp.dir, "bad2.json", defaults));
}
```

## 4. 接回 `main(init)` 与所有权提醒

- 在 `main(init: std.process.Init)` 里直接拿 `init.environ_map` 传给 `applyEnv(&cfg, init.environ_map)`；命令行参数通过 `init.minimal.args.toSlice(init.arena.allocator())` 读取。注意 `init.environ_map` **不是线程安全的**，启动期一次性读完再交给业务线程。
- **`parsed.deinit()` 会释放字符串内存**：本例 `Config` 只有 `u16` / `bool` 值类型；如果字段里有 `[]const u8`，要么 `dupe` 到调用方持有的内存，要么让配置函数接收 `arena` 并把结果放进 Arena。
- **相关篇目**：原子写回配置文件见 [文件系统与路径](/stdlib/fs/#atomic)，动态 `std.json.Value` 见 [std.json](/stdlib/json/#value)。
