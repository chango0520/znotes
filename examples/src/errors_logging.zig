//! 对应文章: content/stdlib/errors-logging.smd
//! 由文章中的 zig 代码块按顺序组装: 补齐默认上下文 (std/Io), 去除重复 import。
//! 适配说明:
//! - 第 4 节日志块的 pub fn main() 改为普通函数 logDemo() 并加 test 调用
//!   (std_options 保留在根模块, 与文章一致);
//! - 第 5 节 CLI 块的 pub fn main(init) 改为 reportFatal(io, err) 普通函数
//!   (去掉 std.process.exit(1), 否则 test 进程会被杀掉) 并加 test;
//! - 第 4 节的纯文本日志输出示例块不是代码, 跳过。
//! 注意: 文章踩坑第 5 条称循环内 defer "累积到函数结束才执行" 是错的,
//! Zig defer 是块作用域, 每轮迭代结束即执行 (见报告)。

const std = @import("std");
const Io = std.Io;

pub const ConfigError = error{
    EmptyName,
    MissingValue,
    InvalidPort,
};

pub const Config = struct {
    name: []const u8,
    port: u16,
};

fn parsePort(raw: []const u8) ConfigError!u16 {
    return std.fmt.parseUnsigned(u16, raw, 10) catch |err| switch (err) {
        error.Overflow, error.InvalidCharacter => error.InvalidPort,
    };
}

pub fn parseConfig(args: []const []const u8) ConfigError!Config {
    if (args.len < 1 or args[0].len == 0) return error.EmptyName;
    if (args.len < 2) return error.MissingValue;
    return .{ .name = args[0], .port = try parsePort(args[1]) };
}

test "error mapping with catch switch" {
    const cfg = try parseConfig(&.{ "demo", "8080" });
    try std.testing.expectEqualStrings("demo", cfg.name);
    try std.testing.expectEqual(@as(u16, 8080), cfg.port);

    try std.testing.expectError(error.EmptyName, parseConfig(&.{ "", "8080" }));
    try std.testing.expectError(error.MissingValue, parseConfig(&.{"demo"}));
    try std.testing.expectError(error.InvalidPort, parseConfig(&.{ "demo", "abc" }));
    try std.testing.expectError(error.InvalidPort, parseConfig(&.{ "demo", "70000" }));
}

test "handling result with if-else and catch fallback" {
    const parsed = parseConfig(&.{ "demo", "bad" }) catch |err| switch (err) {
        error.InvalidPort => Config{ .name = "fallback", .port = 8080 },
        else => return err,
    };
    try std.testing.expectEqual(@as(u16, 8080), parsed.port);

    if (parseConfig(&.{ "demo", "9000" })) |cfg| {
        try std.testing.expectEqual(@as(u16, 9000), cfg.port);
    } else |err| {
        std.debug.print("unexpected: {t}\n", .{err});
        return err;
    }
}

const Profile = struct {
    name: []u8,
    age: u8,
};

fn parseProfile(gpa: std.mem.Allocator, raw: []const u8) !Profile {
    var it = std.mem.splitScalar(u8, raw, ':');
    const name_raw = it.next() orelse return error.MissingName;
    const age_raw = it.next() orelse return error.MissingAge;
    if (name_raw.len == 0) return error.EmptyName;

    const name = try gpa.dupe(u8, name_raw);
    errdefer gpa.free(name);

    const age = std.fmt.parseUnsigned(u8, age_raw, 10) catch return error.InvalidAge;
    return .{ .name = name, .age = age };
}

test "errdefer frees name on later failure" {
    const gpa = std.testing.allocator;
    const p = try parseProfile(gpa, "zig:17");
    defer gpa.free(p.name);
    try std.testing.expectEqualStrings("zig", p.name);
    try std.testing.expectEqual(@as(u8, 17), p.age);

    try std.testing.expectError(error.InvalidAge, parseProfile(gpa, "zig:not-a-number"));
    try std.testing.expectError(error.MissingAge, parseProfile(gpa, "zig"));
}

const log = std.log.scoped(.config);

// 根模块（main.zig）里可以设置全局级别和分 scope 级别
pub const std_options: std.Options = .{
    .log_level = .info,
    .log_scope_levels = &.{
        .{ .scope = .config, .level = .debug },
        .{ .scope = .net, .level = .warn },
    },
};

// 文章原文是 pub fn main() void, 这里改成普通函数以便 test 调用
fn logDemo() void {
    log.debug("loading config", .{});
    log.info("config loaded", .{});
    log.warn("using default port", .{});
}

test "scoped log demo" {
    logDemo();
}

fn run(io: Io) !void {
    _ = io;
    return error.DemoFailure;
}

// 文章原文是 pub fn main(init: std.process.Init) void, 末尾 std.process.exit(1);
// 这里抽成普通函数 (exit 仍应只出现在真正的 main 最外层), 以便 test 调用
fn reportFatal(io: Io, err: anyerror) void {
    var buf: [256]u8 = undefined;
    var ew = Io.File.stderr().writerStreaming(io, &buf);
    ew.interface.print("fatal: {t}\n", .{err}) catch {};
    ew.interface.flush() catch {};
}

test "cli top-level error handling" {
    const io = std.testing.io;
    run(io) catch |err| {
        try std.testing.expectEqual(error.DemoFailure, err);
        reportFatal(io, err);
        return;
    };
    return error.TestUnexpectedResult;
}
