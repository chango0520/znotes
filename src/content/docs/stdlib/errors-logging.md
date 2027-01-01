---
title: "错误处理、资源管理与日志：让失败不泄漏资源"
description: "错误集设计、try/catch/switch、defer/errdefer、std.log 作用域日志与 CLI 退出码，一次理清。"
---

## 1. 先把错误当值看

Zig 的错误不是异常，而是函数返回类型的一部分：`!T` 会自动推导出一个错误集，`ConfigError!T` 则把可能出现的错误精确写进函数签名。两种写法各有用途：

- **库/模块边界写显式错误集**：调用方一眼知道要处理哪些失败分支；组合多个错误集时用 `||`（例如 `ParseError || Io.File.OpenError`）；
- **内部辅助函数可以用推断错误集 `!T`**：少写样板，但不要在公开 API 里用 `anyerror` 偷懒（仅在顶层日志/回调等确实不关心具体分支时使用）。

```zig
const std = @import("std");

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
```

这里把 `std.fmt.parseUnsigned` 的底层错误统一映射成语义更清楚的 `error.InvalidPort`，调用方不需要知道数字解析细节。

## 2. try / catch / if-else：三种处理姿势

| 写法 | 适用场景 |
|---|---|
| `try expr` | 当前函数也返回错误，继续向上传播 |
| `expr catch fallback` | 出错时给默认值或转成别的错误 |
| `expr catch \|err\| switch (err)` | 按错误类型分别处理/映射 |
| `if (expr) \|value\| { ... } else \|err\| { ... }` | 成功和失败都要做不同动作 |

```zig
const std = @import("std");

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
```

> 小提醒：`catch |err| switch (err)` 里的 `else => return err` 会把没列出的错误原样传播。别到处写 `catch unreachable`，那只是把错误变成运行时崩溃。

## 3. defer 与 errdefer：资源释放的两把锁

- `defer`：**离开当前块作用域时执行**——正常落到块尾、`return`、`break`/`continue`、错误向上传播，都会触发；多个 `defer` 按后进先出（LIFO）顺序执行。注意它不是万能保险：`panic` 不是异常展开（默认直接终止进程）、`std.process.exit()` 也不跑 `defer`，这两种情况注册的释放语句都不会执行；
- `errdefer`：**只有作用域因为返回错误而退出时才执行**，成功返回不执行。

典型模式是“先申请，再注册释放，然后继续可能失败的操作”：

```zig
const std = @import("std");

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
```

`parseProfile` 里如果 `parseUnsigned` 失败，`errdefer` 会把前面 `dupe` 出来的 `name` 释放掉；测试用的是 `std.testing.allocator`，一旦泄漏会直接让测试失败。同理，拿锁之后写 `defer mutex.unlock(io);`，打开文件之后写 `defer file.close(io);`。

## 4. 作用域日志：std.log

`std.log` 自带级别（`err / warn / info / debug`）和作用域（scope），正式程序统一走它，而不是到处 `std.debug.print`：

```zig
const std = @import("std");

const log = std.log.scoped(.config);

// 根模块（main.zig）里可以设置全局级别和分 scope 级别
pub const std_options: std.Options = .{
    .log_level = .info,
    .log_scope_levels = &.{
        .{ .scope = .config, .level = .debug },
        .{ .scope = .net, .level = .warn },
    },
};

pub fn main() void {
    log.debug("loading config", .{});
    log.info("config loaded", .{});
    log.warn("using default port", .{});
}
```

默认日志实现输出到 stderr，格式是 `级别(scope): 消息`（`warn` 级别打印为 `warning`）：

```
debug(config): loading config
info(config): config loaded
warning(config): using default port
```

> 在 `zig test` 里看到的格式不一样：test runner 会接管日志，打印成 `[config] (warn): using default port`，而且默认只显示 `warn` 及以上级别——上面例子里的 `debug`/`info` 在测试输出里看不到，不是代码没执行，是被 test runner 过滤了。

几点实践建议：

- 库代码用 `std.log.scoped(.my_lib)`，别用默认 scope 和业务应用抢命名空间；
- 级别是编译期过滤的：默认全局级别随构建模式走（Debug 显示 `debug`，Release 只到 `info`），被过滤的日志不产生格式化开销。但 `log_scope_levels` 的分 scope 覆盖优先于全局——像上面把 `.config` 设成 `.debug`，Release 构建里这条 `log.debug` 照样输出；反过来把某个吵闹的 scope 设成 `.warn`，Debug 构建里它也只报警告。
- 日志是给运维/用户看的，错误处理的返回值是给调用方看的，两边不要互相替代。

## 5. CLI 顶层错误收口与退出码

`pub fn main() !void` 遇到错误会打印错误返回栈并以非零状态退出，调试很方便；但正式 CLI 通常想在顶层统一打印一条干净的错误信息，并控制退出码：

```zig
const std = @import("std");
const Io = std.Io;

fn run(io: Io) !void {
    _ = io;
    return error.DemoFailure;
}

pub fn main(init: std.process.Init) void {
    const io = init.io;
    run(io) catch |err| {
        var buf: [256]u8 = undefined;
        var ew = Io.File.stderr().writerStreaming(io, &buf);
        // 已处于兜底致命错误输出路径，写入 stderr 失败无处可报
    ew.interface.print("fatal: {t}\n", .{err}) catch {};
        ew.interface.flush() catch {};
        std.process.exit(1);
    };
}
```

这里有两个细节：

1. 写 stderr 用的是带缓冲的 `Io.File.Writer`，**最后必须 `flush()`**，否则错误信息可能留在缓冲区里；
2. `std.process.exit(1)` 会立刻结束进程，**不会执行任何 `defer`**。所以它只应该出现在最外层收口处，普通函数仍然用 `return error` 让 `defer`/`errdefer` 正常跑完。

## 6. 踩坑预警

1. **申请后忘记紧跟 `errdefer`**：中间任何一步失败都会泄漏，测试时用 `std.testing.allocator` 立刻能抓出来。
2. **`defer` 写太晚**：如果 `try` 已经失败返回，后面再写 `defer` 根本没注册上；释放语句要紧贴资源获取成功之后。
3. **用 `anyerror` 暴露公共 API**：调用方没法穷举处理，也没法靠类型检查发现漏掉的错误。
4. **`catch {}` 吞掉错误**：至少记录日志或返回明确的错误，特别别在文件写入/网络发送失败时静默继续。
5. **误以为循环里的 `defer` 会累积**：这是 Go 的语义，不是 Zig 的。Zig 的 `defer` 是块作用域，写在循环体里，每轮迭代结束就执行，不会拖到函数结束。真正要注意的是峰值：一轮之内申请很多资源、都 `defer` 到本轮末尾才释放，单轮的内存/句柄峰值照样可能很高；以及资源在循环外申请、循环外释放时，它会一直活到那个外层作用域结束。
