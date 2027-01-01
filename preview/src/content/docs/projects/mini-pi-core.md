---
title: "Mini-Pi（一）：Agent Loop、工具抽象与 Mock 确定性单测"
description: "借鉴 pi 的极简哲学，用 Zig 构建零外部依赖的 Coding Agent 核心循环、类型擦除 Tool/Provider 接口与确定性单测。"
---

> 本系列分四篇构建一个极简 Coding Agent Harness —— **Mini-Pi**（1 套 OpenAI-compatible SSE 协议 + 4 个核心工具 + JSONL 会话 + 轻量交互 CLI）。完整可编译实现见仓库 `examples/src/mini_pi.zig`。

<div id="series" class="legacy-anchor"></div>

## 1. 系列路线与为什么选 `pi` 风格？

市面上的 Agent 框架动辄几十层抽象，反而把本质掩盖了。`pi` 证明了一件事：**一个好用的 Coding Agent 核心其实小得惊人**——就是「消息列表 + LLM 流式调用 + 4 个文件/命令工具 + append-only 会话日志」。

这正好和 ZNotes 一直贯彻的解耦原则严丝合缝，我们拆成四篇：

1. **本篇（core）**：数据模型、类型擦除 `Tool` / `Provider` 接口、有界 `runAgentLoop`、用内存 Mock 零 API Key 跑通多轮 tool call；
2. **[第二篇（sse + tools）](/znotes/projects/mini-pi-sse/)**：接上 `std.http.Client` 与 SSE 流式分片解析，以及 `read` / `write` / `edit` 路径沙箱工具和必须经确认才执行的 `bash`；
3. **[第三篇（session）](/znotes/projects/mini-pi-session/)**：JSONL 会话持久化与尾行容错，并起一个本地 Mock SSE `std.http.Server` 跑通完整端到端闭环；
4. **[第四篇（cli 外壳）](/znotes/projects/mini-pi-cli/)**：交互式 `main(init)`、TTY/`NO_COLOR` 自适应 ANSI 渲染器、`[y/N]` `bash` 确认器与双 Arena REPL。

<div id="flow" class="legacy-anchor"></div>

## 2. 发送一条 prompt 后，发生了什么？

先把全景看清，后面写什么才有数。你在终端敲一句「修一下这个 bug」回车，到屏幕上出现最终回答，中间其实是一个循环在转：

```
用户输入 prompt
  │
  ▼
1. 组装 messages（harness 本地）
   system + 历史 + 本条 user
  │
  ▼
2. 发请求（harness 发给模型）
   messages 全量 + tools 定义
  │
  ▼
3. 模型推理，SSE 流式返回
   harness 解析 content /
   tool_calls / usage
  │
  ▼
4. 校验：截断或非法调用
   -> 整轮拒绝，循环结束
  │
  有 tool_calls？
    无 -> 输出最终回答，结束
    有 -> 继续第 5 步
  │
  ▼
5. 本地逐个执行工具
   read/write/edit 过路径沙箱
   bash 先经用户确认
  │
  ▼
6. 结果追加为 tool 消息
   └─ 回到第 2 步，再来一轮

全程旁路：
  Event 广播进度
  meter 累计 token / 耗时
  JSONL 逐条落盘（第三篇）
```

逐步看「谁在工作」。最关键的认知先说：**模型只做推理决策，harness 做一切实事。**

1. **组装 messages（harness）**：system prompt、之前的全部历史、你刚输入的这条，拼成一个消息列表。为什么每轮都要全量重发？因为**模型本身无状态**——它不记得上一轮说过什么，「上下文」完全靠 harness 每轮把完整历史重新喂一遍维持。这也是 agent 费用随轮次膨胀的根本原因（第 7 节 meter 盯的就是这个）。
2. **发请求（harness → 模型）**：请求体里除了 messages，还有 **tools 定义**——每个工具的名字、说明、参数 JSON Schema。模型靠这份说明书才知道自己能调什么；不带 tools，模型永远只会回文本。
3. **推理与流式返回（模型 → harness）**：模型读完历史，做一个决策：要么直接回答，要么「我想调 read 工具，参数是这个路径」。注意它输出的只是**调用意图**（工具名 + 参数 JSON），它自己读不了你的文件、跑不了你的命令。响应以 SSE 流式分片回来，harness 边收边拼出 content、tool_calls 和尾随的 usage。
4. **校验（harness）**：执行前先查——输出被截断（`finish_reason` 是 `length`/`content_filter`）时参数可能不完整，整轮拒绝执行；tool_call 的 id 重复、为空，同样拒绝。被拒的轮次不进历史、不记 meter。
5. **执行工具（harness 本地）**：逐个真正干活。`read`/`write`/`edit` 先过路径沙箱（只许工作区内相对路径，拒 `.git`/`.env*`）；`bash` 不是沙箱，执行前必须经用户确认，默认拒绝。工具报错不中断循环——错误文本作为 tool 结果喂回模型，让它自己修正。
6. **追加结果、再来一轮（harness）**：assistant 消息和每个工具结果都追加进 messages，然后回到第 2 步全量重发。模型看到工具结果后继续决策：再调工具，或者收尾回答。

循环什么时候停？三条终止条件：

- **正常结束**：模型某一轮只回文本、没有 tool_calls——这就是最终回答；
- **撞上限**：轮数达到 `max_steps` 还没收尾，强制停并标记 `hit_limit`，此时最后那段文本只是中间过程，不能当结论；
- **被拒绝**：校验不过（截断、非法 tool_call）或 provider 出错，整轮作废、错误上抛，历史保持干净。

全程还有三条旁路在工作：`Event` 把「文本到了、工具开始、工具完成、meter 快照」广播给 CLI 刷界面（循环本身不碰 stdout）；meter 累计轮数/工具数/token/耗时；messages 逐条落盘 JSONL，下次启动能恢复会话——落盘由调用方驱动，loop 本身不碰磁盘。

三篇正好对应流程的三段：**本篇（core）**写循环骨架与接口——消息模型、Provider/Tool 抽象、`runAgentLoop`、meter；**第二篇（sse + tools）**接真实网络与工具执行——SSE 解析、请求体、沙箱与 bash 确认；**第三篇（session）**管落盘恢复——JSONL 持久化与端到端联调。读的时候对着上面这张图，就知道每段代码在流程的哪个位置。

<div id="arch" class="legacy-anchor"></div>

## 3. 核心模块边界（core 层）

逻辑上分三层（完整实现合并在 `examples/src/mini_pi.zig` 一个文件里，每层有注释标明边界）：

```
core     # 零网络、零磁盘：Message / Event / Tool / Provider / runAgentLoop
sse+tools# SSE 解析器 + std.http.Client + 工作区工具 (read/write/edit/bash)
session  # JSONL append-only 会话持久化 + 本地 Mock SSE 端到端测试
```

core 层只依赖 `std` 里的基础容器和格式化——**不管将来换成 OpenAI、Ollama、本地 mock 还是测试桩，核心循环一行都不用改**。

<div id="types" class="legacy-anchor"></div>

## 4. 消息模型与类型擦除接口

Zig 没有 trait/interface 关键字，最地道的小型接口写法就是 **“函数指针 + `ctx: *anyopaque`”**（标准库的 `std.mem.Allocator` 和 `std.Io` 都是这个套路）：

```zig
const std = @import("std");

pub const Role = enum {
    system,
    user,
    assistant,
    tool,
};

pub const ToolCall = struct {
    id: []const u8,
    name: []const u8,
    arguments_json: []const u8,
};

pub const Message = struct {
    role: Role,
    content: []const u8 = "",
    tool_calls: []const ToolCall = &.{},
    tool_call_id: ?[]const u8 = null,
};

/// 单轮 token 用量。上游不给 usage 时为 null——meter 显示未知，
/// 绝不拿 0 冒充（0 会让人以为这轮免费）。
pub const Usage = struct {
    prompt_tokens: u64 = 0,
    completion_tokens: u64 = 0,
};

pub const AssistantTurn = struct {
    content: []const u8 = "",
    tool_calls: []const ToolCall = &.{},
    /// 上游 finish_reason。length/content_filter 表示输出被截断，
    /// loop 会拒绝执行其中的工具调用（arguments 可能不完整）。
    finish_reason: ?[]const u8 = null,
    /// 本轮 token 用量（SSE 尾随 usage 块解析而来）；上游没给则 null。
    usage: ?Usage = null,
};

pub const Tool = struct {
    name: []const u8,
    description: []const u8,
    /// JSON Schema 对象原文，原样嵌入请求体的 tools[].function.parameters。
    /// 模型靠它知道参数长什么样——不带 tools 定义，模型根本不会调工具。
    parameters_json: []const u8,
    ctx: *anyopaque,
    execute_fn: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, args_json: []const u8) anyerror![]const u8,

    pub fn execute(self: Tool, arena: std.mem.Allocator, args_json: []const u8) ![]const u8 {
        return self.execute_fn(self.ctx, arena, args_json);
    }
};

pub const Provider = struct {
    ctx: *anyopaque,
    /// tools 必须传给 provider：真实请求要把工具定义发给模型，否则模型不知道有工具可调。
    complete_fn: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, messages: []const Message, tools: []const Tool) anyerror!AssistantTurn,

    pub fn complete(self: Provider, arena: std.mem.Allocator, messages: []const Message, tools: []const Tool) !AssistantTurn {
        return self.complete_fn(self.ctx, arena, messages, tools);
    }
};

pub const Event = union(enum) {
    assistant_text: []const u8,
    tool_start: ToolCall,
    tool_done: struct { id: []const u8, output: []const u8, is_error: bool },
    turn_limit: usize,
    /// 每轮校验通过后广播当前 meter 快照，CLI 拿它刷一行状态栏。
    meter_update: Meter,
};
```

用 tagged union `Event` 把执行过程往外广播，CLI 可以拿来打终端进度、测试可以拿来录事件序列，循环本身不碰 `stdout`。

<div id="loop" class="legacy-anchor"></div>

## 5. 有界 Agent Loop

整个 Agent 循环的核心其实不大，但边界必须一次想全：

1. **轮数上限 `max_steps`**：防止模型陷入死循环烧光 token；
2. **单轮 `tool_call` 数量上限**：`max_steps` 只限轮数，模型一轮返回一万个调用照样能把费用和副作用打爆；
3. **工具输出截断上限**：输出原样进历史、每轮全量重发，不封顶上下文和费用是 O(n²) 膨胀；
4. **turn 校验**：空 id、重复 id、空 name 直接拒绝；`finish_reason` 是 `length`/`content_filter` 说明输出被截断，其中的工具调用绝不执行；
5. **历史一致性**：provider 出错或校验失败时本轮不追加任何消息；校验通过后先预留容量再追加 assistant + 全部 tool 结果，避免 OOM 留下「有 `tool_calls` 没 tool 结果」的残缺历史——那种历史发给真实 API 直接 400；
6. **工具报错不中断循环**：未知工具、执行失败都把错误文本作为 `.tool` 消息喂回模型，让它自我修正；
7. **统一用 `arena`** 承载本轮消息与工具结果，整次运行结束一把释放（代价是长会话内存只涨不放，CLI 层应按轮次重置 arena）。

```zig
pub const LoopConfig = struct {
    max_steps: usize = 16,
    max_tool_calls_per_turn: usize = 16,
    max_tool_output_bytes: usize = 32 * 1024,
    /// 给了 io 才能量耗时（0.17 的时钟在 Io 上）；null 时 meter
    /// 的 elapsed 恒为 0。core 层保持零依赖，所以 io 可选注入。
    io: ?Io = null,
    /// meter 费用估算单价（每百万 token）；0 = 不显示费用。
    prompt_price_per_million: f64 = 0,
    completion_price_per_million: f64 = 0,
};

fn validateTurn(turn: AssistantTurn, cfg: LoopConfig) !void {
    if (turn.finish_reason) |fr| {
        if (std.mem.eql(u8, fr, "length")) return error.ResponseTruncated;
        if (std.mem.eql(u8, fr, "content_filter")) return error.ContentFiltered;
    }
    if (turn.tool_calls.len > cfg.max_tool_calls_per_turn) return error.TooManyToolCalls;
    for (turn.tool_calls, 0..) |call, i| {
        if (call.id.len == 0 or call.name.len == 0) return error.InvalidToolCall;
        for (turn.tool_calls[0..i]) |prev| {
            if (std.mem.eql(u8, prev.id, call.id)) return error.InvalidToolCall;
        }
    }
}
```

循环主体（完整版见 `examples/src/mini_pi.zig` 的 `runAgentLoop`，这里节选骨架）：

```zig
pub fn runAgentLoop(
    arena: std.mem.Allocator,
    provider: Provider,
    tools: []const Tool,
    messages: *std.ArrayList(Message),
    cfg: LoopConfig,
    event_ctx: ?*anyopaque,
    on_event: ?*const fn (ctx: ?*anyopaque, ev: Event) void,
) !LoopResult {
    // 节选：略去 on_event 广播与 meter 记账，完整实现见 examples/src/mini_pi.zig
    var last_text: []const u8 = "";
    for (0..cfg.max_steps) |step| {
        const turn = try provider.complete(arena, messages.items, tools);
        try validateTurn(turn, cfg);
        try messages.ensureUnusedCapacity(arena, 1 + turn.tool_calls.len);

        if (turn.content.len > 0) last_text = turn.content;
        messages.appendAssumeCapacity(.{
            .role = .assistant,
            .content = turn.content,
            .tool_calls = turn.tool_calls,
        });
        if (turn.tool_calls.len == 0) {
            return .{ .turns = step + 1, .final_text = last_text, .hit_limit = false };
        }

        for (turn.tool_calls) |call| {
            var is_error = false;
            const raw = if (findTool(tools, call.name)) |tool|
                tool.execute(arena, call.arguments_json) catch |err| blk: {
                    is_error = true;
                    break :blk try arena.print("tool error: {t}", .{err});
                }
            else blk: {
                is_error = true;
                break :blk try arena.print("unknown tool: {s}", .{call.name[0..@min(call.name.len, 64)]});
            };
            const output = try truncateOutput(arena, raw, cfg.max_tool_output_bytes);
            messages.appendAssumeCapacity(.{
                .role = .tool,
                .content = output,
                .tool_call_id = call.id,
            });
        }
    }
    // hit_limit 时 final_text 只是中间文本，不是模型的最终答复，
    // 调用方必须看 hit_limit 标志，别把 "checking..." 当结论。
    return .{ .turns = cfg.max_steps, .final_text = last_text, .hit_limit = true };
}
```

<div id="tests" class="legacy-anchor"></div>

## 6. 零 API Key 单测：MockProvider 验证多轮工具调用

测试里最容易踩的坑是：**别在 `MockProvider.complete` 里返回指向局部栈数组的 `&calls` 切片**，要像下面这样用 `a.dupe(ToolCall, &.{...})` 分配在传入的 `arena` 里：

```zig
test "runAgentLoop executes multi-turn tool call with mock provider" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const MockProvider = struct {
        step: usize = 0,
        fn complete(ctx: *anyopaque, a: std.mem.Allocator, msgs: []const Message, tools: []const Tool) !AssistantTurn {
            // provider 必须拿到工具定义，否则真实请求发不出 tools
            try std.testing.expectEqual(@as(usize, 1), tools.len);
            const self: *@This() = @ptrCast(@alignCast(ctx));
            defer self.step += 1;
            if (self.step == 0) {
                const calls = try a.dupe(ToolCall, &.{.{
                    .id = "call_1",
                    .name = "echo",
                    .arguments_json = "{\"text\":\"hello\"}",
                }});
                return .{ .content = "checking...", .tool_calls = calls };
            }
            const last = msgs[msgs.len - 1];
            try std.testing.expectEqual(Role.tool, last.role);
            try std.testing.expectEqualStrings("echoed:{\"text\":\"hello\"}", last.content);
            return .{ .content = "done!" };
        }
    };
    const EchoTool = struct {
        fn run(_: *anyopaque, a: std.mem.Allocator, args: []const u8) ![]const u8 {
            return a.print("echoed:{s}", .{args});
        }
    };

    var mock: MockProvider = .{};
    var dummy: u8 = 0;
    const tools = [_]Tool{.{
        .name = "echo",
        .description = "echo args",
        .parameters_json = "{\"type\":\"object\"}",
        .ctx = &dummy,
        .execute_fn = EchoTool.run,
    }};
    const provider: Provider = .{ .ctx = &mock, .complete_fn = MockProvider.complete };

    var msgs: std.ArrayList(Message) = .empty;
    try msgs.append(arena, .{ .role = .user, .content = "say hello" });

    const res = try runAgentLoop(arena, provider, &tools, &msgs, .{ .max_steps = 4 }, null, null);
    try std.testing.expect(!res.hit_limit);
    try std.testing.expectEqual(@as(usize, 2), res.turns);
    try std.testing.expectEqualStrings("done!", res.final_text);
    try std.testing.expectEqual(@as(usize, 4), msgs.items.len);
}
```

<div id="meter" class="legacy-anchor"></div>

## 7. Meter 与极简 prompt：把「省 token」变成可测量的实验

微软的 Freehand 把 pi 的极简路线推到极限：约 200 词 system prompt、一个 bash 工具、上下文全甩给模型，外加一行实时显示 token/费用/耗时的 meter。它的效率结论（前沿模型上更便宜）有个前提——**模型档位够高**；模型一降档（弱模型、中转站偷偷换小模型），结果直接反转。所以 Mini-Pi 只偷两样能验证的：**meter** 和**极简 prompt 对照开关**，工具集和 bash 权限确认不砍。

先说 meter。agent 的费用主要来自每轮全量重发历史，不盯着数字，「极简 prompt 省多少」「工具输出截断省多少」全是体感。实现就三步：`AssistantTurn` 带上可选 `usage`（上游不给就是 `null`，显示 `?`，绝不拿 0 冒充免费）；`Meter` 累加轮数/工具数/token/耗时；每轮校验通过后经 `Event.meter_update` 广播快照，`LoopResult` 带汇总。费用单价默认 0 不显示——各家和中转站价格不一，写死必然错，配了每百万 token 单价才估算：

```zig
pub const Meter = struct {
    turns: usize = 0,
    tool_calls: usize = 0,
    prompt_tokens: u64 = 0,
    completion_tokens: u64 = 0,
    /// 有 usage 数据的轮数；< turns 说明 token 总数只是下限。
    usage_turns: usize = 0,
    elapsed_ms: u64 = 0,
    prompt_price_per_million: f64 = 0,
    completion_price_per_million: f64 = 0,

    pub fn recordTurn(self: *Meter, usage: ?Usage, tool_calls: usize) void {
        self.turns += 1;
        self.tool_calls += tool_calls;
        if (usage) |u| {
            self.usage_turns += 1;
            self.prompt_tokens += u.prompt_tokens;
            self.completion_tokens += u.completion_tokens;
        }
    }
    // format() 输出一行，如：
    // [meter] turns=3 tools=5 prompt=12.3k completion=1.2k elapsed=8.4s
    // 全无 usage 时 prompt=? completion=?；部分轮次有数据标 (partial usage)
};
```

usage 从哪来？请求体带 `stream_options: {include_usage: true}`，流末尾会多一个 `choices: []` 的 usage 尾随块（解析细节在下一篇）。耗时要 `LoopConfig.io`——0.17 的时钟挂在 `Io` 上，core 层零依赖所以可选注入，不给就恒为 0。

再说极简 prompt。两个常量、一个选择器，调用方把 `systemMessage(mode)` 塞进 `messages[0]`；loop 本身不注入 system 消息——历史归调用方管，loop 偷偷加消息会破坏会话回放一致性：

```zig
pub const PromptMode = enum { full, minimal };

pub const minimal_system_prompt =
    \\You are a coding agent in a workspace. Tools: read, write, edit
    \\(relative paths only), bash (sh; user approves each command).
    \\Do the task directly. Read before editing. Fix tool errors
    \\instead of repeating them. Never read secrets. When done,
    \\summarize briefly and stop. Be concise.
;

pub fn systemMessage(mode: PromptMode) Message {
    return .{ .role = .system, .content = systemPrompt(mode) };
}
```

对照实验的正确跑法：**同一任务、同一模型、同一中转站**，`.full` 和 `.minimal` 各跑一遍，比 meter 的 prompt token 和工具调用错误率。只换 prompt 一个变量——同时换模型或中转站，分不清是 prompt 的功劳还是模型档位的功劳。两个提醒：极简 prompt 省的是每轮重发的固定开销，任务越长轮次越多越明显，单轮任务几乎无差；它赌的是模型能自己补全纪律，弱模型上工具调用错误率会先崩，meter 上的 token 省了、返工轮次涨了，总账可能更贵——这正是要亲手测而不是信论文的原因。还有一条底线：两种模式下工具集和 bash 确认都不许砍，极简的是 prompt，不是安全边界。

下一篇我们把真正的 **SSE 流式 LLM 客户端** 和**工作区工具**接进来——先把话说清：`read`/`write`/`edit` 是路径沙箱，`bash` 不是，它靠执行前确认保命。
