---
title: "Mini-Pi（四）：交互式 CLI、轻量 ANSI 渲染与分层 Arena"
description: "给 Mini-Pi 接上真正能跑的交互式外壳：环境变量与参数解析、TTY/NO_COLOR 自适应 ANSI 渲染、[y/N] bash 确认器与每轮 reset 的双 Arena REPL。"
---

> 完整可编译实现见仓库 `examples/src/mini_pi.zig`（含 4 个 CLI 内存单测）。前三篇：[核心循环](/projects/mini-pi-core/) · [SSE 与工具权限](/projects/mini-pi-sse/) · [JSONL 会话](/projects/mini-pi-session/)。

## 1. 为什么先做轻量 CLI，而不是全屏 TUI？

前面三篇把 Mini-Pi 的核心库做干净了：`runAgentLoop`、`OpenAiProvider`、`WorkspaceTools`、`SessionStore` 都不碰终端。要让它变成真能日常跑起来的工具，只差一层薄外壳。

这里故意**不上** termios raw mode / alt-screen 全屏 TUI，而是做**行内流式 ANSI 外壳**：

- 不吞终端滚屏历史，SSH / tmux / 日志管道都友好；
- 没有 POSIX termios / Windows VT 的平台分叉负担；
- 渲染器、确认器、REPL 依然只依赖 `*Io.Reader` / `*Io.Writer`，零 TTY、零 API Key 直接进单测。

## 2. CLI 参数解析与 `TTY` / `NO_COLOR` 开关

默认值来自环境变量（`OPENAI_BASE_URL` / `OPENAI_API_KEY` / `OPENAI_MODEL` / `NO_COLOR`），再用命令行参数覆盖（`--session`、`--prompt-mode=full|minimal`、`--model=...`、`--base-url=...`、`--max-steps=...`、`--prompt-price=...`、`--no-color`）。

颜色输出遵循最简单的终端礼仪——重定向到管道或设了 `NO_COLOR` 就自动变纯文本：

```zig
pub fn shouldUseColor(is_tty: bool, no_color_env: ?[]const u8) bool {
    if (!is_tty) return false;
    if (no_color_env) |v| return v.len == 0;
    return true;
}
```

在 `main(init)` 里通过 `Io.File.stdout().isTty(io) catch false` 判断是否为交互终端。

## 3. `TerminalRenderer`：消费 `Event` 的轻量 ANSI 渲染器

核心循环早就通过 tagged union `Event` 往外广播状态，渲染器只需接住这 5 个分支并做单行截断预览（防止超长工具参数/报错刷屏）：

```zig
pub const TerminalRenderer = struct {
    out: *Io.Writer,
    use_color: bool = false,

    pub fn render(self: *TerminalRenderer, ev: Event) void {
        switch (ev) {
            .assistant_text => |text| { /* 原文输出并补换行 */ },
            .tool_start => |call| { /* [tool] name <80B 预览> */ },
            .tool_done => |done| { /* -> ok (NB) 或 -> err: <首行 120B> */ },
            .turn_limit => |n| { /* [limit] reached max_steps=N */ },
            .meter_update => |m| {
                // 用栈上 FixedBufferAllocator 格式化状态行，零堆分配
                var fba_buf: [512]u8 = undefined;
                var fba: std.heap.FixedBufferAllocator = .init(&fba_buf);
                const line = m.format(fba.allocator()) catch return;
                self.styled(ansi_dim, line);
                self.out.writeByte('\n') catch return;
                self.out.flush() catch {};
            },
        }
    }

    pub fn onEvent(ctx: ?*anyopaque, ev: Event) void {
        const ptr = ctx orelse return;
        const self: *TerminalRenderer = @ptrCast(@alignCast(ptr));
        self.render(ev);
    }
};
```

> 关键点：把 `*TerminalRenderer` 擦除成 `?*anyopaque` 传给 `runAgentLoop`，循环本身仍然一行终端代码都没有。

## 4. `PromptApprover`：`[y/N]` 默认拒绝的 `bash` 确认器

`bash` 不是沙箱，交互确认必须 **fail-closed（默认拒绝）**：

```zig
pub const PromptApprover = struct {
    in: *Io.Reader,
    out: *Io.Writer,
    use_color: bool = false,

    fn approveImpl(ctx: *anyopaque, command: []const u8) bool {
        const self: *PromptApprover = @ptrCast(@alignCast(ctx));
        // 打印 [bash?] <command> 与 Allow command? [y/N] 并 flush ...
        var line_buf: [512]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&line_buf);
        const raw = (readLineAlloc(fba.allocator(), self.in, 256) catch return false) orelse return false;
        const ans = std.mem.trim(u8, raw, " \t\r");
        return std.ascii.eqlIgnoreCase(ans, "y") or std.ascii.eqlIgnoreCase(ans, "yes");
    }

    pub fn approver(self: *PromptApprover) Approver {
        return .{ .ctx = self, .approve_fn = approveImpl };
    }
};
```

空回车、EOF、`n`、`no` 或任何读错误都会返回 `false`，直接拦下命令执行。

## 5. 分层 Arena REPL：长会话不再只涨不放

前几篇留过一个已知问题：单轮 Arena 在长会话里只涨不放（生命周期取舍见 [分配器实战：ArenaAllocator](/stdlib/allocators/#arena)）。CLI 外壳把它拆成两层：

- **`history_arena`**：只存跨轮留存的 `messages`；
- **`scratch_state`**：承载单轮输入、HTTP/SSE 分片、工具输出，每轮结束执行 `defer _ = scratch_state.reset(.retain_capacity);`。

因为每轮结束都会重置 `scratch_state`，本轮新产生的 `assistant` / `tool` 消息必须通过 **`cloneMessage(history_arena, m)` 深拷贝** 进长期历史，否则下一轮就会读到悬垂切片：

```zig
const added = turn_msgs.items[start_len + 1 ..];
try messages.ensureUnusedCapacity(history_arena, added.len);
for (added) |m| {
    messages.appendAssumeCapacity(try cloneMessage(history_arena, m));
}
if (store) |s| {
    for (messages.items[start_len..]) |m| {
        try s.appendMessage(scratch, m);
    }
}
```

- `runAgentLoop` 失败时，调用 `messages.shrinkRetainingCapacity(start_len)` 回滚未完成的 `user` 消息，保持会话历史完整；
- 空行跳过，输入 `/quit` / `/exit` / `exit` 或遇到 EOF 干净退出。

## 6. 内存单测覆盖

新增 4 个纯内存测试（全部在 `examples/src/mini_pi.zig` 里随 CI 运行）：

- **`parseCliArgs` / `shouldUseColor`**：环境变量默认值、CLI 覆盖、`NO_COLOR` 与非 TTY 禁色、非法参数错误分支；
- **`PromptApprover`**：表驱动验证 `y`/`YES`/`  yes  ` 放行，以及 `n`/空回车/EOF 拒绝；
- **`TerminalRenderer`**：纯文本模式保证零 `\x1b[` 转义码，彩色模式验证 ANSI 转义和多行错误只取首行；
- **`runRepl`**：多轮 `MockProvider` + `tmpDir` 会话持久化 + `scratch_state.reset(.retain_capacity)` 后验证上一轮历史消息依然完好。

## 7. 已知边界

- 当前还是行缓冲 stdin REPL，不支持方向键历史/行内编辑（需要时再接 readline 或独立做 raw-mode TUI 专题）；
- `std.http.Client` 仍无内置单请求超时与自动重试，上下文窗口裁剪也留作后续独立扩展。
