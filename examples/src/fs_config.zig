//! 对应文章: content/stdlib/fs-config.smd
//! 由文章中的 zig 代码块按顺序组装: 补齐默认上下文 (std/Io/path), 去除重复 import。
//! 文章全部代码块均为完整可组装片段, 无跳过内容。

const std = @import("std");
const Io = std.Io;
const path = Io.Dir.path;

test "path helpers" {
    const gpa = std.testing.allocator;
    const joined = try path.join(gpa, &.{ "config", "app", "settings.json" });
    defer gpa.free(joined);
    const expected_join = "config" ++ path.sep_str ++ "app" ++ path.sep_str ++ "settings.json";
    try std.testing.expectEqualStrings(expected_join, joined);

    const resolved = try path.resolveAlloc(gpa, &.{ "config", "..", "data", "notes" });
    defer gpa.free(resolved);
    const expected_resolved = "data" ++ path.sep_str ++ "notes";
    try std.testing.expectEqualStrings(expected_resolved, resolved);

    const expected_dir = "config" ++ path.sep_str ++ "app";
    try std.testing.expectEqualStrings(expected_dir, path.dirname(joined).?);
    try std.testing.expectEqualStrings("settings.json", path.basename(joined));
    try std.testing.expectEqualStrings(".json", path.extension(joined));
    try std.testing.expect(path.isAbsolute(if (path.sep == '/') "/etc/hosts" else "C:\\hosts"));
    try std.testing.expect(!path.isAbsolute("config/app"));
}

test "tmpDir file test with walk and stat" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "data/nested");
    try tmp.dir.writeFile(io, .{
        .sub_path = "data/nested/a.txt",
        .data = "hello zig",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "data/b.txt",
        .data = "b",
    });

    const st = try tmp.dir.statFile(io, "data/nested/a.txt", .{});
    try std.testing.expectEqual(@as(u64, 9), st.size);
    try std.testing.expectEqual(Io.File.Kind.file, st.kind);

    const content = try tmp.dir.readFileAlloc(io, "data/nested/a.txt", gpa, .limited(1024));
    defer gpa.free(content);
    try std.testing.expectEqualStrings("hello zig", content);

    var dir = try tmp.dir.openDir(io, "data", .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(gpa);
    defer walker.deinit();

    var paths: std.ArrayList(u8) = .empty;
    defer paths.deinit(gpa);
    while (try walker.next(io)) |entry| {
        // entry.path 指向 walker 内部缓冲区，下一轮就会失效，需要保存就 dupe
        try paths.appendSlice(gpa, entry.path);
        try paths.append(gpa, ';');
    }
    const expected_nested = "nested" ++ path.sep_str ++ "a.txt;";
    try std.testing.expect(std.mem.find(u8, paths.items, expected_nested) != null);
    try std.testing.expect(std.mem.find(u8, paths.items, "b.txt;") != null);
}

fn writeAtomic(dir: Io.Dir, io: Io, file_path: []const u8, data: []const u8) !void {
    var af = try dir.createFileAtomic(io, file_path, .{
        .replace = true,  // 目标已存在时允许替换
        .make_path = true, // 自动创建父目录
    });
    defer af.deinit(io); // 即使中途失败也会清理临时文件

    try af.file.writeStreamingAll(io, data);
    try af.replace(io); // 原子把临时文件换上目标路径
}

test "atomic write replaces existing file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeAtomic(tmp.dir, io, "config.json", "{\"port\":8080}");
    try writeAtomic(tmp.dir, io, "config.json", "{\"port\":9090}");

    const raw = try tmp.dir.readFileAlloc(io, "config.json", gpa, .limited(1024));
    defer gpa.free(raw);
    try std.testing.expectEqualStrings("{\"port\":9090}", raw);
}

pub const Config = struct {
    port: u16 = 8080,
    debug: bool = false,
    workers: u16 = 4,
};

// 反序列化用全 optional 结构体，区分“JSON 没写该字段”和“写了值”。
// 注意：区分不了“没写”和“显式写 null”——两者都是 null、都被忽略；
// 真要区分得先解析成 std.json.Value 再逐字段检查。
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

// 语义校验：能解析不等于合法。port=0 是让 OS 随机选端口、workers=0 喂给
// 线程池会直接报错，配置层就该拦下，别等启动后才炸。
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
        // 取舍：容忍未知字段方便向前兼容，但配置项拼写错误（如 "prot"）
        // 也会被静默忽略、悄悄用默认值。介意的话改成 false 让它直接报错。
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
    // 先全部解析到临时副本、校验通过再提交：否则 APP_PORT 合法而 APP_DEBUG
    // 非法时，函数返回错误但 cfg.port 已经被改掉，调用方拿到半更新配置。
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
    try std.testing.expectEqual(@as(u16, 6), cfg.workers); // 未出现在 JSON 中，保留传入的 defaults

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("APP_PORT", "9000");
    try env.put("APP_DEBUG", "0");
    try env.put("APP_WORKERS", "8");
    try applyEnv(&cfg, &env);
    try std.testing.expectEqual(@as(u16, 9000), cfg.port);
    try std.testing.expectEqual(false, cfg.debug);
    try std.testing.expectEqual(@as(u16, 8), cfg.workers);

    try env.put("APP_WORKERS", "bad");
    try std.testing.expectError(error.InvalidWorkers, applyEnv(&cfg, &env));

    // 半更新防护：APP_PORT 合法但 APP_DEBUG 非法时，cfg 必须原样不动
    try env.put("APP_PORT", "1234");
    try env.put("APP_DEBUG", "maybe");
    try env.put("APP_WORKERS", "8");
    try std.testing.expectError(error.InvalidBool, applyEnv(&cfg, &env));
    try std.testing.expectEqual(@as(u16, 9000), cfg.port);

    // 语义校验：port=0 / workers=0 能解析但不合法
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.json", .data = "{\"port\":0}" });
    try std.testing.expectError(error.InvalidPort, loadConfigFromFile(gpa, io, tmp.dir, "bad.json", defaults));
    try tmp.dir.writeFile(io, .{ .sub_path = "bad2.json", .data = "{\"workers\":0}" });
    try std.testing.expectError(error.InvalidWorkers, loadConfigFromFile(gpa, io, tmp.dir, "bad2.json", defaults));
}
