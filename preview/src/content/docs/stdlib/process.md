---
title: "std.process：参数、环境变量与子进程管理"
description: "掌握 init.minimal.args 与 Environ.Map、std.process.run 捕获输出与超时限制、std.process.spawn 管道通信以及退出码与无 shell 安全边界。"
---

## 1. 读取当前进程的参数与环境变量

入口 `main(init: std.process.Init)` 已经把参数和环境准备好，直接取用即可：

```zig
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena); // []const [:0]const u8
    const home = init.environ_map.get("HOME") orelse "";
    std.debug.print("argv[0]={s} argc={d} HOME={s}\n", .{ args[0], args.len, home });
}
```

> `init.environ_map` **不是线程安全的**——程序启动时一次性读取或拷贝，不要在多线程里并发读写。命令行分层配置模式见 [配置管理](/stdlib/config/)。

## 2. `std.process.run`：执行命令并捕获输出

只需要启动一个外部程序、等它跑完并拿到 stdout/stderr 时，优先用 `std.process.run`：

```zig
const std = @import("std");
const Io = std.Io;

test "process.run captures stdout and checks term" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const res = try std.process.run(gpa, io, .{
        .argv = &.{ "sh", "-c", "printf 'hello zig\\n'" },
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    try std.testing.expect(res.term.success());
    try std.testing.expectEqualStrings("hello zig", std.mem.trimEnd(u8, res.stdout, "\r\n"));
}
```

**两类失败要分开处理**：

- **启动失败**：可执行文件不存在或无权限时，`run` 直接返回错误（如 `error.FileNotFound`、`error.AccessDenied`）；
- **运行后失败**：子进程成功启动但返回非零退出码，`run` 本身**不会报错**，必须自己检查 `res.term`（`std.process.Child.Term`）：

| `Term` 分支 | 含义 |
| --- | --- |
| `.exited => \|code\|` | 正常退出，`code` 为 `u8` 退出码（`0` 才算 `res.term.success()`） |
| `.signal` | 被信号终止（如 `SIGKILL` / `SIGTERM`） |
| `.stopped` | 被信号暂停 |
| `.unknown` | 其他无法归类的终止状态 |

## 3. 没有 Shell：安全边界与 `cwd` / 环境白名单 / 超时

`std.process.run` 和 `spawn` 都**不经过 shell**——`argv` 里的每一项会原样传给目标程序。`&.{ "ls", "*.zig" }` 会直接去找名叫 `*.zig` 的文件，不会展开通配符，也不会解析 `$VAR` 或 `|`。这恰恰避免了解析引号和命令注入；除非确实需要 shell 语法，否则不要包一层 `sh -c`，更不要把用户输入拼进 shell 字符串。

运行不可信或可能挂起的命令时，建议同时加上 **环境白名单、工作目录、输出上限和超时**：

```zig
test "process.run with env whitelist, limits and timeout" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("APP_GREETING", "hi");
    try env.put("PATH", "/usr/local/bin:/usr/bin:/bin");

    const res = try std.process.run(gpa, io, .{
        .argv = &.{ "sh", "-c", "printf '%s' \"$APP_GREETING\"" },
        .environ_map = &env,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
        .timeout = .{ .duration = .{
            .raw = .fromMilliseconds(2000),
            .clock = .awake,
        } },
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    try std.testing.expectEqualStrings("hi", res.stdout);

    // 不存在的可执行文件会在 run 阶段直接返回 error.FileNotFound
    try std.testing.expectError(error.FileNotFound, std.process.run(gpa, io, .{
        .argv = &.{"definitely-no-such-program-znotes"},
    }));
}
```

- 超过 `stdout_limit` / `stderr_limit` 返回 `error.StreamTooLong`；
- 超过 `timeout` 返回 `error.Timeout`，`run` 内部会自动 `kill` 子进程（已产生的部分输出会丢弃）。

## 4. `std.process.spawn`：流式管道与实时交互

`run` 会把全部输出缓存进内存。如果是长任务、要继承当前终端输出，或者需要往子进程 `stdin` 写数据，改用 `std.process.spawn` + `child.wait(io)`：

```zig
test "process.spawn pipes stdin and reads stdout" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var child = try std.process.spawn(io, .{
        .argv = &.{"sort"},
        .stdin = .pipe,
        .stdout = .pipe,
    });
    defer child.kill(io); // 中途出错提前返回时兜底清理；wait 成功后为空操作

    // 写完必须关闭 stdin 并置 null，否则 sort 永远等不到 EOF，也不应被 wait 重复关闭
    try child.stdin.?.writeStreamingAll(io, "pear\napple\nfig\n");
    child.stdin.?.close(io);
    child.stdin = null;

    var rbuf: [1024]u8 = undefined;
    var sr = child.stdout.?.reader(io, &rbuf);
    const out = try sr.interface.allocRemaining(gpa, .limited(64 * 1024));
    defer gpa.free(out);

    const term = try child.wait(io);
    try std.testing.expect(term.success());
    try std.testing.expectEqualStrings("apple\nfig\npear\n", out);
}
```

## 5. 踩坑预警

1. **忘了检查 `res.term`**：子进程返回非零退出码时 `try std.process.run(...)` 不会报错，容易拿着空输出继续跑。
2. **忘了释放 `res.stdout` / `res.stderr`**：两者都是调用方拥有的堆切片，都要 `defer gpa.free(...)`（或传 `arena`）。
3. **管道双向大量读写导致死锁**：OS 管道缓冲区有限，如果一边往 `stdin` 灌大量数据、子进程同时往 `stdout` 回写大量数据而你没读，双方会互相卡死；大流量场景优先走临时文件或并发读取。
4. **写完 `child.stdin` 忘了 `close`**：子进程永远等不到 EOF，程序直接挂死。
5. **跨平台命令差异**：`sh`、`sort`、`ls` 是 Unix 工具，Windows 内建命令（如 `dir`）需经 `cmd /c` 调用；真正跨平台的程序（如 `zig`、`git`）直接写进 `argv` 即可。
