//! 对应文章: content/stdlib/config.smd

const std = @import("std");
const Io = std.Io;

pub const Config = struct {
    port: u16 = 8080,
    debug: bool = false,
    workers: u16 = 4,
};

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

    try env.put("APP_WORKERS", "bad");
    try std.testing.expectError(error.InvalidWorkers, applyEnv(&cfg, &env));

    try env.put("APP_PORT", "1234");
    try env.put("APP_DEBUG", "maybe");
    try env.put("APP_WORKERS", "8");
    try std.testing.expectError(error.InvalidBool, applyEnv(&cfg, &env));
    try std.testing.expectEqual(@as(u16, 9000), cfg.port);

    try tmp.dir.writeFile(io, .{ .sub_path = "bad.json", .data = "{\"port\":0}" });
    try std.testing.expectError(error.InvalidPort, loadConfigFromFile(gpa, io, tmp.dir, "bad.json", defaults));
    try tmp.dir.writeFile(io, .{ .sub_path = "bad2.json", .data = "{\"workers\":0}" });
    try std.testing.expectError(error.InvalidWorkers, loadConfigFromFile(gpa, io, tmp.dir, "bad2.json", defaults));
}
