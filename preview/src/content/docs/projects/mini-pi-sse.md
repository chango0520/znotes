---
title: "Mini-Pi（二）：流式 HTTP/SSE 客户端与工具权限模型"
description: "用可扩容按行读取解析 OpenAI-compatible SSE、请求体真正带 tools 定义；read/write/edit 是路径沙箱，bash 不是沙箱、靠确认+超时+环境白名单保命。"
---

> 完整可编译实现见仓库 `examples/src/mini_pi.zig`。接上一篇 [Mini-Pi（一）](/projects/mini-pi-core/)。

## 1. 这一篇要解决哪两件事？

把 core 层接到真实世界，只差两层适配器：

1. **流式 LLM 客户端**：通过 [std.http.Client](/stdlib/http-client/) 发 `POST /v1/chat/completions`（`stream: true`），请求体**真正带上 `tools` 定义**，配合 [std.json](/stdlib/json/) 从 SSE 流里边读边拼 `delta.content` 与分片到达的 `delta.tool_calls.function.arguments`；
2. **四个核心工具**：`read`、`write`、`edit` 绑定在工作区 `Io.Dir` 上做**路径沙箱**；`bash` 通过 [std.process](/stdlib/process/) 执行且**不是沙箱**——它以你的全部权限执行命令，靠执行前确认、超时和环境白名单保命。这一条先说清，免得把演示代码当安全边界用。

## 2. 先认识 SSE：它是什么？

上一篇流程图第 3 步写的是「模型推理，SSE 流式返回」——先说清 SSE 是什么，再看解析器怎么读它。

SSE 全称 **Server-Sent Events**（服务器推送事件）。它解决的问题很具体：普通 HTTP 是「发请求 → 等完整响应 → 结束」，而模型生成几百上千个 token 要几秒到几十秒，等全部生成完才返回，用户就得对着空白干等。SSE 让服务器在**同一个 HTTP 响应里一段段往外推**，生成一点推一点，你在聊天界面看到的打字机效果就是它。

长什么样？响应头声明 `Content-Type: text/event-stream`，正文是纯文本事件流，每条事件以 `data: ` 开头、空行分隔，最后用 `[DONE]` 收尾：

```
data: {"choices":[{"delta":{"content":"你"}}]}

data: {"choices":[{"delta":{"content":"好"}}]}

data: [DONE]
```

就这么简单：没有二进制帧、没有握手协议，就是一行行文本。`delta` 是「增量」的意思——每条事件只带新生成的碎片，客户端把碎片按顺序拼起来才是完整回答。工具调用也一样，`delta.tool_calls` 里的 `arguments` 是 JSON 字符串碎片，一片片到达，拼完才能解析。

为什么不用 WebSocket？SSE 是服务器到客户端的**单向**推送，WebSocket 是双向通道。LLM 场景恰好是单向的：你发一次请求，模型哗哗往回吐，中间不需要你插话。单向够用、还复用普通 HTTP，所以 OpenAI、DeepSeek 等各家的流式接口用的都是 SSE。

但有个关键难点先说在前面：**网络分片和事件边界毫无关系**。TCP 只保证字节按序到达，不保证一次 `read` 读到的正好是一条完整事件——一条 `data:` 可能被切成三段到达，也可能三条事件挤在一次读取里。所以解析器不能假设「读到一行 = 一条事件」，必须自己攒字节、按行切分、再按空行组装事件。这正是下一节要处理的事。

## 3. SSE 解析：先修长行，再谈健壮性

如果直接用 `reader.takeDelimiter('\n')` 逐行读，有个系统性盲区：**行长受 reader 内部 buffer 上限约束**，超了返回 `error.StreamTooLong` 整条流挂掉。而单测用 `Io.Reader.fixed(全文)`，buffer 就是全文，永远测不出来。真实场景里模型写一个 >4KB 的文件，`arguments` 单行 JSON 必然超限——核心用例直接挂。

解法是可扩容按行读取：`streamDelimiterLimit` 把一行流式写进 `Io.Writer.Allocating`，行长只受显式上限约束，不受 buffer 大小约束。SSE 与下一篇的 JSONL 共用这个 `readLineAlloc`：

```zig
pub fn readLineAlloc(arena: std.mem.Allocator, reader: *Io.Reader, max_bytes: usize) !?[]u8 {
    var aw: Io.Writer.Allocating = .init(arena);
    // 多给 1 字节额度：行长恰好 = max_bytes 时分隔符不该触发超限。
    _ = reader.streamDelimiterLimit(&aw.writer, '\n', .limited(max_bytes + 1)) catch |err| switch (err) {
        error.StreamTooLong => return error.LineTooLong,
        error.WriteFailed => return error.OutOfMemory,
        error.ReadFailed => return error.ReadFailed,
    };
    const line = aw.written();
    if (line.len > max_bytes) return error.LineTooLong;

    // streamDelimiterLimit 不消费分隔符。peek 到 '\n' 是完整一行；
    // peek 到 EOF 是没换行结尾的最后一行（或干脆没数据）。
    const next = reader.peek(1) catch |err| switch (err) {
        error.EndOfStream => return if (line.len == 0) null else line,
        error.ReadFailed => return error.ReadFailed,
    };
    std.debug.assert(next[0] == '\n');
    reader.toss(1);
    return line;
}
```

解析器本体还要处理这些真实世界情况（完整版见 examples 的 `parseSseStream`）：

- **多行 `data:`**：SSE 规范允许一个事件拆多行、空行才派发，逐行当 JSON 解析会报错；
- **上限全套**：行长、content 总量、单 call 的 arguments 总量、`tool_calls` 的 `index` 上限——恶意/故障端点给 `index: 1000000000` 不能让我们分配十亿个槽位；
- **`{"error": ...}` 错误块**：choices 为空但这不是成功，必须报错，绝不能静默吞掉返回空 turn；
- **`finish_reason`**：捕获并带回 core 层，`length`/`content_filter` 时拒绝执行工具调用；
- **id/name 重发去重**：规范端点只在第一片给 id/name，有些兼容端点每片重发完整值，盲目 append 会拼成 `call_1call_1`/`readread`。启发式合并：新片以已有内容为前缀是重发完整值、替换；已有内容以新片为前缀是重发、忽略；否则当增量片段 append；
- **半截槽位报错**：index 跳号留下的全空槽位跳过，有 arguments 没 id/name 的半截槽位报 `InvalidToolCall`，不造空 id 调用；
- CRLF、首行 BOM、注释行都正常处理；每块 JSON 用独立 arena 解析完即释放（别挂在轮次 arena 上，否则中间块会累积到整轮结束）；
- **usage 尾随块**：请求带 `stream_options: {include_usage: true}` 后，流末尾多一个 `choices: []`、只有 `usage: {prompt_tokens, completion_tokens}` 的块。别把它当垃圾忽略，而是解析进 `AssistantTurn.usage` 喂给上一篇的 meter；普通块里 `usage: null` 要容忍，上游干脆不给 usage 时保持 `null`（meter 显示 `?`，不拿 0 冒充）。个别兼容端点不认 `stream_options` 会 400，真撞上再把它做成可关选项。

单测不需要网络，但要测长行就不能只用 `Reader.fixed`——把 SSE 写进临时文件、用 256 字节小 buffer 的 file reader 读，`arguments` 单行 >8KB 必须过。examples 里就是这么测的。

## 4. 请求体必须带 tools（`OpenAiProvider`）

设计 LLM 客户端时最容易漏的坑不在解析，在发送：如果请求体只有 `model`/`stream`/`messages` 而**漏掉 `tools`**，真实模型根本不知道 `read`/`write`/`edit`/`bash` 存在，永远不会调工具；而测试里的 mock 服务端如果不看请求体、无条件返回 tool_call，端到端测试还会假绿。

修法分三步：core 层 `Tool` 带 `parameters_json`（JSON Schema 原文）、`Provider.complete` 把 `tools` 传进来、请求体构造抽成纯函数 `buildRequestBody` 可直接单测：

```zig
// buildRequestBody 节选：tools 段
if (tools.len > 0) {
    try jw.objectField("tools");
    try jw.beginArray();
    for (tools) |t| {
        try jw.beginObject();
        try jw.objectField("type");
        try jw.write("function");
        try jw.objectField("function");
        try jw.beginObject();
        try jw.objectField("name");
        try jw.write(t.name);
        try jw.objectField("description");
        try jw.write(t.description);
        try jw.objectField("parameters");
        // parameters_json 是 Schema 原文，校验是 JSON 对象后原样嵌入，
        // 不能用 jw.write（那会把它当字符串再包一层引号）。
        try jw.beginWriteRaw();
        try aw.writer.writeAll(t.parameters_json);
        jw.endWriteRaw();
        try jw.endObject();
        try jw.endObject();
    }
    try jw.endArray();
    try jw.objectField("tool_choice");
    try jw.write("auto");
}
```

另外两个客户端细节：

- **非 200 不再压成无信息错误**：状态码和响应体（截断 8KB）存进 `last_status`/`last_error_body`，401/429/500 能分清；
- **明文 http 防呆**：`http://` + 非本机地址 + 有 API key 直接拒绝（`error.InsecureHttpUrl`），本地 Ollama/vLLM/mock 走 `127.0.0.1` 不受影响。

已知限制如实说：`std.http.Client` 这里没有请求超时，上游挂起 agent 就挂起；也没有重试。真要日常用，这两样得在 CLI 层补（或换带超时的传输层）。

## 5. 工具权限模型：三个沙箱 + 一个不是

先把模型说清，再看代码：

| 工具 | 边界 | 防线 |
|---|---|---|
| `read`/`write`/`edit` | 路径沙箱 | 相对路径校验 + 拒 `.git`/`.env` + `resolve_beneath` |
| `bash` | **无沙箱，用户全部权限** | 执行前确认（默认拒绝）+ 超时 kill + 环境白名单 + 输出上限 |

`bash` 能 `cat ~/.ssh/id_rsa`、`rm -rf ~`、`curl … | sh`，cwd 在工作区只是起始目录。路径沙箱在它面前只防模型手滑写错相对路径。**确认弹窗才是防线，而且确认前要真的看清命令**——提示注入（模型读了恶意仓库文件）正是冲着让你闭眼点确认来的。

### 路径沙箱

```zig
pub fn safeWorkspacePath(raw: []const u8) ?[]const u8 {
    if (raw.len == 0 or path.isAbsolute(raw)) return null;
    if (std.mem.findScalar(u8, raw, 0) != null) return null;
    if (std.mem.findScalar(u8, raw, '\\') != null) return null;
    var it = std.mem.splitScalar(u8, raw, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, ".."))
            return null;
        // .git 有全部历史与配置，.env 通常是密钥，工作区内也不许碰。
        if (std.mem.eql(u8, seg, ".git") or std.mem.eql(u8, seg, ".env") or
            std.mem.startsWith(u8, seg, ".env.")) return null;
    }
    return raw;
}
```

`write`/`edit` 走原子写（`createFileAtomic` + `replace`），父目录不存在自动创建，已有文件保留原权限位（否则编辑脚本丢可执行位）。两个已知残余风险不藏着：`createFileAtomic` 没有 `resolve_beneath` 选项，写前先用 `resolve_beneath` 打开已有文件校验一次挡符号链接逃逸，但校验与 replace 之间有 TOCTOU 窗口，父目录本身是符号链接也挡不住；`resolve_beneath` 在不支持的平台上会被忽略。

`edit` 的唯一匹配按 1 字节步进数出现次数、算上重叠：`old="aa"`、原文 `"aaa"` 是出现 2 次，必须报 `AmbiguousMatch`（如果从 `first+len` 后继续找，会漏掉重叠匹配并误判唯一）。

### bash：确认 + 超时 + 环境白名单

```zig
pub const Approver = struct {
    ctx: *anyopaque,
    approve_fn: *const fn (ctx: *anyopaque, command: []const u8) bool,
    pub fn approve(self: Approver, command: []const u8) bool {
        return self.approve_fn(self.ctx, command);
    }
};

// WorkspaceTools.bash 节选
const approver = self.approver orelse return error.CommandNotApproved;
if (!approver.approve(command)) return error.CommandNotApproved;

// 环境白名单：只透传 PATH/HOME/LANG 等，*_KEY/*_TOKEN/*_SECRET
// 以及一切没列出的变量都不进子进程。白名单比黑名单可靠。
var env = std.process.Environ.Map.init(arena);
defer env.deinit();
if (self.parent_environ) |parent| {
    for (env_whitelist) |key| {
        if (parent.get(key)) |value| try env.put(key, value);
    }
}
if (env.get("PATH") == null) try env.put("PATH", "/usr/local/bin:/usr/bin:/bin");

const res = std.process.run(arena, self.io, .{
    .argv = &.{ "sh", "-c", command },
    .cwd = .{ .dir = self.root },
    .environ_map = &env,
    .stdout_limit = .limited(self.max_cmd_bytes),
    .stderr_limit = .limited(self.max_cmd_bytes),
    .timeout = .{ .duration = .{
        .raw = .fromMilliseconds(@intCast(self.shell_timeout_ms)),
        .clock = .awake,
    } },
}) catch |err| switch (err) {
    error.Timeout => return arena.print(
        "exit=timeout after {d}ms (process killed, partial output discarded)",
        .{self.shell_timeout_ms},
    ),
    error.StreamTooLong => return arena.print(
        "exit=output-too-large (limit {d} bytes per stream)",
        .{self.max_cmd_bytes},
    ),
    else => return err,
};
```

几个如实交代的点：跑的是 POSIX `sh` 不是 bash（Debian 上是 dash），工具描述里写清了；超时后部分输出拿不回来（`process.run` 丢弃），如实告诉模型；后台进程、fork 炸弹、写满磁盘、联网都不受限——确认环节是你唯一的闸门。

最后 `asTools()` 把 4 个方法打包成 `[4]Tool`（每个带 description 和 parameters schema），塞进 `runAgentLoop` 即可。下一篇 [Mini-Pi（三）](/projects/mini-pi-session/) 继续做 JSONL 会话持久化与本地 Mock SSE 端到端联调；第四篇 [Mini-Pi（四）](/projects/mini-pi-cli/) 再接上交互式 CLI 外壳。
