---
title: "Mini-Pi（三）：JSONL 会话持久化与本地 SSE 收官联调"
description: "append-only JSONL 会话：尾行修复闭环、中间坏行报错、0600 权限与文件锁；本地 Mock SSE 服务端校验 Authorization 与 tools 定义后跑通端到端。"
---

> 完整可编译实现见仓库 `examples/src/mini_pi.zig`。前两篇：[核心循环](/projects/mini-pi-core/) · [SSE 与工具权限模型](/projects/mini-pi-sse/)。

## 1. 为什么 `pi` 用 Append-Only JSONL 存会话？

很多人一想到存对话历史就去设计 SQLite 表或每次重写整份大 JSON。`pi` 选择了更狠也更稳的方案——**一行一条 JSON 消息的 `.jsonl` 文件**：

- **写入是 O(1) 追加**：不用每次把整段历史重新序列化；
- **崩溃恢复简单**：进程被 `kill -9` 时前面写完的行完好，只需处理最后一条可能写一半的残行；
- **好排查、好迁移**：`cat session.jsonl`、`jq`、`grep` 直接肉眼看全过程。

实现 JSONL 会话时有三个常见陷阱，这篇逐个避开：尾行只容忍不修复、中间坏行静默丢弃、长行读不回来。

## 2. `SessionStore`：尾行修复是闭环，不是容忍

如果朴素地对任何解析失败的行都 `continue` 跳过，会产生三个严重问题：

1. **中间坏行静默丢弃**：丢一条 tool 结果，历史里就出现孤儿 `tool_calls`，恢复后发给真实 API 直接 400；丢 user 消息，对话悄悄变义。中间行损坏必须报错；
2. **半截尾行只容忍不修复**：恢复后直接 append，新 JSON 会接在残行后面拼成一行坏数据，第一条新消息被吞、以后每次 load 都丢它；
3. **`takeDelimiter` 长行上限**：一条长工具输出就让整个会话读不回来（和 SSE 篇同一个坑）。

这里的规则写死为：

- 只有**最后一行且没有换行结尾**时才容忍解析失败（崩溃残行）；完整但缺换行的最后一行正常接受；
- `open` 时做修复：半截残行**截断掉**，完整末行**补换行**，之后追加永远从干净的行边界开始；
- 行长走可扩容读取（和 SSE 共用 `readLineAlloc` 的思路，整文件解析时按行切片），上限是显式配置不是 buffer 大小；
- 文件以 **0600 权限**创建（会话里有工具输出和文件内容，别让同机其他用户读），打开时拿**排他锁**（双进程同开一个会话会交错写坏，拿不到锁报 `SessionLocked`）；
- append 是单次定位写；`sync_on_append` 可选打开做 `file.sync` 落盘。注意 `flush` 只交 OS 不等于落盘，`sync` 也只保证文件内容、目录项耐久还需同步父目录，`std.Io` 未暴露 `Dir.sync`，这里不假装做到。

```zig
// parseSessionBytes 节选：中间坏行报错，只有无换行的尾行可容忍
const parsed = std.json.parseFromSlice(Message, arena, line, .{
    .ignore_unknown_fields = true,
}) catch {
    if (!has_newline) {
        // 半截尾行：容忍，但 valid_len 停在它之前，
        // open 时截断掉，后续追加才不会拼在残行后面。
        result.truncated_tail = true;
        return result;
    }
    return error.CorruptSessionLine;
};
```

```zig
// SessionStore.open 节选：0600 + 排他锁 + 尾行修复
// （完整版含 Windows 平台分支与已有文件的 setPermissions 处理，见 examples/src/mini_pi.zig）
const file = try dir.createFile(io, file_path, .{
    .read = true,
    .truncate = false, // 千万别用默认 truncate，历史当场清零
    .permissions = @fromBackingInt(0o600),
});
if (!try file.tryLock(io, .exclusive)) return error.SessionLocked;

const bytes = try dir.readFileAlloc(io, file_path, arena, .limited(limits.max_file_bytes));
const parsed = try parseSessionBytes(arena, bytes, limits);
var end_offset: u64 = @intCast(parsed.valid_len);
if (parsed.truncated_tail) {
    try file.setLength(io, end_offset);
} else if (parsed.missing_final_newline) {
    try file.writePositionalAll(io, "\n", end_offset);
    end_offset += 1;
}
```

测试覆盖：append/load 内容逐项相等（不只比条数）、半截尾行修复后追加可回放、完整末行缺换行补齐、中间坏行报错、16KB 长行、0600 权限位。

已知限制：没有 schema 版本字段，格式演进靠 `ignore_unknown_fields` 硬扛；整文件读入内存解析，会话文件上限 64MB，超了要做 compaction 而不是硬读。

## 3. 收官联调：mock 必须校验请求，不能假绿

端到端测试最怕假绿：如果 mock 服务端不看请求内容、无条件返回 `tool_call`，那就算「请求体漏发 `tools`」这种致命 bug 也照样绿灯。所以这里的 mock 服务端做三项硬校验，缺一不可：

1. **`Authorization: Bearer test-key`** 头存在且正确；
2. **请求体含 `"tools"`、`"write"` 和 `"parameters"`**——工具定义真的发出去了；
3. **第二轮请求体含工具结果**（`wrote note.txt`）——tool 消息真的回喂了。

流程不变：`std.http.Server` 在 `127.0.0.1:0` 起假 OpenAI SSE 服务端，真实 `OpenAiProvider` + `runAgentLoop` + `WorkspaceTools` 跑 2 步对话（第 1 轮流式下发 `write` 创建 `note.txt`，第 2 轮确认完成），最后会话落盘 JSONL 并逐项比对回放内容。零外网、零 API Key。完整测试见 `examples/src/mini_pi.zig` 的 e2e 用例。

## 4. 再往真实日常工具走一步

到这里骨架是真的能跑、能测、边界说清的了。要变成每天顺手使用的 CLI，按顺序加薄壳：

1. **薄 CLI 入口 + 分层 Arena**：已在 [Mini-Pi（四）：交互式 CLI 与轻量 ANSI 渲染](/projects/mini-pi-cli/) 实现（参数/环境解析、`TTY`/`NO_COLOR` ANSI 输出、`[y/N]` 确认器与双 Arena REPL）；
2. **HTTP 超时与重试**：当前客户端没有请求超时，上游挂起 agent 就挂起，日常用之前先补；
3. **上下文窗口裁剪**：保留 `system` + 最近 N 轮，或用 JSONL 记一条 compaction 摘要。

至此，从 `syntax` → `stdlib` → `advanced` → `minigrep` / `tcp-echo` / HTTP 服务器 → Mini-Pi 的实战闭环收官。比代码本身更值钱的一条原则是：**文档和宣称不许跑在实现前面**——「沙箱」「抗崩溃」「已实测」每个词都要有测试或代码撑着，撑不住就改词或补代码。
