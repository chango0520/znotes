//! Mini-Pi 完整实现（单文件）：Agent Loop + OpenAI-compatible SSE 客户端
//! + 工作区工具 + JSONL 会话。对应文章 content/projects/mini-pi-*.smd 三篇，
//! 文章里是节选讲解，完整可编译代码以本文件为准。
//! 验证: zig test examples/src/mini_pi.zig
//!
//! 权限模型（先说清，别误会）：
//! - read/write/edit 是**路径沙箱**：只允许工作区内的相对路径，拒绝
//!   绝对路径、`..`、`.git`/`.env` 等敏感路径，打开文件叠加 resolve_beneath。
//! - bash **不是沙箱**：它以你的全部用户权限执行模型给的命令，cwd 只是
//!   起始目录。路径沙箱在 bash 面前只防模型手滑写错相对路径，防不住
//!   `cat ~/.ssh/id_rsa`。所以 bash 必须经 approver 确认（默认无 approver
//!   就拒绝执行），并带超时、环境白名单和输出上限。确认弹窗才是防线，
//!   而且确认前请真的看清命令——提示注入（读恶意仓库文件）会让模型
//!   试图把密钥外发，闭着眼睛点确认等于没有防线。

const std = @import("std");
const Io = std.Io;
const path = Io.Dir.path;

// ===========================================================================
// 1. 核心类型与 Agent Loop（零网络、零磁盘）
// ===========================================================================

pub const Role = enum { system, user, assistant, tool };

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
    /// 上游 finish_reason（"stop"/"tool_calls"/"length"/"content_filter"...）。
    /// length/content_filter 表示输出被截断，loop 会拒绝执行其中的工具调用。
    finish_reason: ?[]const u8 = null,
    /// 本轮 token 用量（SSE 尾随 usage 块解析而来）；上游没给则 null。
    usage: ?Usage = null,
};

/// Meter：一行实时显示轮数/工具数/token/耗时（学 Freehand 的 meter）。
/// 为什么值得做：agent 的费用主要来自每轮全量重发历史，不盯着数字，
/// 「极简 prompt 省多少」「工具输出截断省多少」全是体感、没有证据。
/// 单价默认 0 = 不显示费用（各家/中转站价格不一，写死必然错）；
/// 配了每百万 token 单价才显示估算费用，币种由调用方自己约定。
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

    pub fn estimatedCost(self: Meter) f64 {
        return @as(f64, @floatFromInt(self.prompt_tokens)) / 1_000_000.0 * self.prompt_price_per_million +
            @as(f64, @floatFromInt(self.completion_tokens)) / 1_000_000.0 * self.completion_price_per_million;
    }

    fn fmtTokens(arena: std.mem.Allocator, n: u64) ![]const u8 {
        if (n < 1000) return arena.print("{d}", .{n});
        return arena.print("{d:.1}k", .{@as(f64, @floatFromInt(n)) / 1000.0});
    }

    /// 一行输出，如：
    /// [meter] turns=3 tools=5 prompt=12.3k completion=1.2k elapsed=8.4s
    /// 无 usage 数据时 token 显示 ?（未知不是 0）；部分轮次有数据时
    /// 末尾标 (partial)，提醒总数只是下限。
    pub fn format(self: Meter, arena: std.mem.Allocator) ![]u8 {
        var aw: Io.Writer.Allocating = .init(arena);
        const w = &aw.writer;
        try w.print("[meter] turns={d} tools={d} ", .{ self.turns, self.tool_calls });
        if (self.usage_turns == 0) {
            try w.writeAll("prompt=? completion=? ");
        } else {
            try w.print("prompt={s} completion={s} ", .{
                try fmtTokens(arena, self.prompt_tokens),
                try fmtTokens(arena, self.completion_tokens),
            });
        }
        try w.print("elapsed={d:.1}s", .{@as(f64, @floatFromInt(self.elapsed_ms)) / 1000.0});
        if (self.prompt_price_per_million > 0 or self.completion_price_per_million > 0) {
            try w.print(" cost~{d:.4}", .{self.estimatedCost()});
        }
        if (self.usage_turns > 0 and self.usage_turns < self.turns) {
            try w.writeAll(" (partial usage)");
        }
        return aw.written();
    }
};

/// System prompt 两种模式（对照实验用，见文章）：
/// full 是正常版，把工具纪律和安全边界说清；minimal 参考 Freehand（约 200 词）
/// 的极简思路进一步压短，只留运行时说明（约 50 词），决策全甩给模型。同一任务两遍跑、
/// 用 meter 对比 token，就是这个开关存在的全部理由。
/// 警告：极简 prompt 在弱模型/中转站降智时更容易崩（工具调用
/// 错误率飙升），它省的是 token，赌的是模型档位；工具集和
/// bash 权限确认在两种模式下都不许砍。
pub const PromptMode = enum { full, minimal };

pub const full_system_prompt =
    \\You are Mini-Pi, a coding agent working inside a workspace.
    \\You have tools: read, write, edit (workspace-relative paths only;
    \\.git and .env are refused) and bash (POSIX sh, full user
    \\permissions, every command needs user approval).
    \\Rules:
    \\- Read files before editing them; prefer edit over rewriting whole files.
    \\- Keep tool outputs small: read only what you need.
    \\- If a tool returns an error, read it and fix your call; do not repeat
    \\  the identical failing call.
    \\- Never try to read secrets (.env, ~/.ssh, tokens), even via bash.
    \\- When the task is done, reply with a short summary and stop.
    \\- Be concise. No filler, no repeating the user's request back.
;

pub const minimal_system_prompt =
    \\You are a coding agent in a workspace. Tools: read, write, edit
    \\(relative paths only), bash (sh; user approves each command).
    \\Do the task directly. Read before editing. Fix tool errors
    \\instead of repeating them. Never read secrets. When done,
    \\summarize briefly and stop. Be concise.
;

pub fn systemPrompt(mode: PromptMode) []const u8 {
    return switch (mode) {
        .full => full_system_prompt,
        .minimal => minimal_system_prompt,
    };
}

/// 调用方把返回值塞进 messages[0] 即可；loop 本身不注入 system
/// 消息——历史归调用方管，loop 偷偷加消息会破坏会话回放一致性。
pub fn systemMessage(mode: PromptMode) Message {
    return .{ .role = .system, .content = systemPrompt(mode) };
}

pub const Tool = struct {
    name: []const u8,
    description: []const u8,
    /// JSON Schema 对象原文，会原样嵌入请求体的 tools[].function.parameters。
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

pub const LoopConfig = struct {
    max_steps: usize = 16,
    /// 单轮 tool_call 数量上限：max_steps 只限轮数，模型一轮返回一万个
    /// 调用照样能把费用和副作用打爆，所以单轮也要封顶。
    max_tool_calls_per_turn: usize = 16,
    /// 单个工具输出进历史的上限（字节），超出截断并标注。
    /// 工具输出每轮全量重发，不封顶上下文和费用是 O(n²) 膨胀。
    max_tool_output_bytes: usize = 32 * 1024,
    /// 给了 io 才能量耗时（0.17 的时钟在 Io 上）；null 时 meter
    /// 的 elapsed 恒为 0。core 层保持零依赖，所以 io 可选注入。
    io: ?Io = null,
    /// meter 费用估算单价（每百万 token）；0 = 不显示费用。
    prompt_price_per_million: f64 = 0,
    completion_price_per_million: f64 = 0,
};

pub const LoopResult = struct {
    turns: usize,
    final_text: []const u8,
    /// true 时 final_text 只是最后一轮的中间文本，不是模型给出的最终答复。
    hit_limit: bool,
    /// 本次运行的 meter 汇总（轮数/工具数/token/耗时）。
    meter: Meter = .{},
};

pub fn findTool(tools: []const Tool, name: []const u8) ?Tool {
    for (tools) |t| {
        if (std.mem.eql(u8, t.name, name)) return t;
    }
    return null;
}

fn validateTurn(turn: AssistantTurn, cfg: LoopConfig) !void {
    if (turn.finish_reason) |fr| {
        // 截断的输出里 tool_calls 的 arguments 可能不完整，绝不执行。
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

fn truncateOutput(arena: std.mem.Allocator, output: []const u8, max: usize) ![]const u8 {
    if (output.len <= max) return output;
    return arena.print("{s}\n[truncated: {d} more bytes]", .{ output[0..max], output.len - max });
}

/// 历史一致性约定：provider 出错、turn 校验失败时，本轮不往 messages
/// 里追加任何东西；校验通过后先预留容量再追加 assistant + 全部 tool
/// 结果，避免 OOM 留下「有 tool_calls 没 tool 结果」的残缺历史
/// （那种历史发给真实 API 会直接 400）。
pub fn runAgentLoop(
    arena: std.mem.Allocator,
    provider: Provider,
    tools: []const Tool,
    messages: *std.ArrayList(Message),
    cfg: LoopConfig,
    event_ctx: ?*anyopaque,
    on_event: ?*const fn (ctx: ?*anyopaque, ev: Event) void,
) !LoopResult {
    var last_text: []const u8 = "";
    var meter: Meter = .{
        .prompt_price_per_million = cfg.prompt_price_per_million,
        .completion_price_per_million = cfg.completion_price_per_million,
    };
    const start = if (cfg.io) |io| Io.Clock.Timestamp.now(io, .awake) else null;

    for (0..cfg.max_steps) |step| {
        const turn = try provider.complete(arena, messages.items, tools);
        try validateTurn(turn, cfg);
        // 校验通过才记账：被拒的 turn 没进历史，也不该进 meter。
        meter.recordTurn(turn.usage, turn.tool_calls.len);
        if (start) |s| meter.elapsed_ms = @intCast(@max(0, s.untilNow(cfg.io.?).raw.toMilliseconds()));
        if (on_event) |cb| cb(event_ctx, .{ .meter_update = meter });
        try messages.ensureUnusedCapacity(arena, 1 + turn.tool_calls.len);

        if (turn.content.len > 0) {
            last_text = turn.content;
            if (on_event) |cb| cb(event_ctx, .{ .assistant_text = turn.content });
        }
        messages.appendAssumeCapacity(.{
            .role = .assistant,
            .content = turn.content,
            .tool_calls = turn.tool_calls,
        });

        if (turn.tool_calls.len == 0) {
            return .{ .turns = step + 1, .final_text = last_text, .hit_limit = false, .meter = meter };
        }

        for (turn.tool_calls) |call| {
            if (on_event) |cb| cb(event_ctx, .{ .tool_start = call });

            var is_error = false;
            const raw_output = if (findTool(tools, call.name)) |tool|
                tool.execute(arena, call.arguments_json) catch |err| blk: {
                    is_error = true;
                    break :blk try arena.print("tool error: {t}", .{err});
                }
            else blk: {
                is_error = true;
                // 未知工具名是模型输出，截断后再拼进历史，避免注入超长文本。
                const shown = call.name[0..@min(call.name.len, 64)];
                break :blk try arena.print("unknown tool: {s}", .{shown});
            };
            const output = try truncateOutput(arena, raw_output, cfg.max_tool_output_bytes);

            if (on_event) |cb| cb(event_ctx, .{ .tool_done = .{
                .id = call.id,
                .output = output,
                .is_error = is_error,
            } });
            messages.appendAssumeCapacity(.{
                .role = .tool,
                .content = output,
                .tool_call_id = call.id,
            });
        }
    }

    if (on_event) |cb| cb(event_ctx, .{ .turn_limit = cfg.max_steps });
    return .{ .turns = cfg.max_steps, .final_text = last_text, .hit_limit = true, .meter = meter };
}

// ===========================================================================
// 2. 可扩容按行读取（SSE 与 JSONL 共用）
// ===========================================================================

/// 读一行（不含 '\n'），行长只受 max_bytes 约束，不受 reader 内部
/// buffer 大小约束——这是和 takeDelimiter 的关键区别：后者要求整行
/// 放进固定 buffer，模型写个 >4KB 的文件 arguments 单行就超限挂掉。
/// 返回 null 表示 EOF 且无数据；最后一行没有换行符也会正常返回。
/// 返回的切片分配在 arena 上。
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

    // streamDelimiterLimit 不消费分隔符。peek 到 '\n' 说明是完整一行；
    // peek 到 EOF 说明这是没换行结尾的最后一行（或干脆没数据）。
    const next = reader.peek(1) catch |err| switch (err) {
        error.EndOfStream => return if (line.len == 0) null else line,
        error.ReadFailed => return error.ReadFailed,
    };
    std.debug.assert(next[0] == '\n');
    reader.toss(1);
    return line;
}

// ===========================================================================
// 3. SSE 流式解析
// ===========================================================================

pub const SseLimits = struct {
    max_line_bytes: usize = 1024 * 1024,
    max_content_bytes: usize = 1024 * 1024,
    max_args_bytes: usize = 1024 * 1024,
    /// tool_call index 上限：恶意/故障端点给 index=1e9 不能让我们
    /// 试图分配十亿个槽位。index 必须 < max_tool_calls。
    max_tool_calls: usize = 64,
};

const StreamToolCallBuf = struct {
    id: std.ArrayList(u8) = .empty,
    name: std.ArrayList(u8) = .empty,
    args: std.ArrayList(u8) = .empty,
};

const SseChunk = struct {
    choices: []const struct {
        delta: struct {
            content: ?[]const u8 = null,
            tool_calls: ?[]const struct {
                index: usize = 0,
                id: ?[]const u8 = null,
                function: ?struct {
                    name: ?[]const u8 = null,
                    arguments: ?[]const u8 = null,
                } = null,
            } = null,
        } = .{},
        finish_reason: ?[]const u8 = null,
    } = &.{},
    /// 上游错误块 {"error": {...}}：choices 为空但这不是成功，必须报错。
    @"error": ?std.json.Value = null,
    /// 尾随 usage 块（请求带 stream_options.include_usage 才有）：
    /// choices 为空、只有 usage。普通块里 usage 为 null 或缺失。
    usage: ?Usage = null,
};

/// id/name 的增量拼接。规范端点只在第一片给 id/name，后续片省略；
/// 但有些兼容端点每片重发完整 id/name，盲目 append 会拼成
/// "call_1call_1"/"readread"。启发式：新片以已有内容为前缀 → 是
/// 重发的完整值，替换；已有内容以新片为前缀 → 重发，忽略；
/// 否则当作增量片段 append。真·分片 id 且互为前缀的极端情况
/// 理论上会误判，但 id/name 分片本身就不符合 OpenAI 协议。
fn mergeIdName(arena: std.mem.Allocator, buf: *std.ArrayList(u8), incoming: []const u8) !void {
    if (incoming.len == 0) return;
    if (buf.items.len == 0) return buf.appendSlice(arena, incoming);
    if (std.mem.startsWith(u8, incoming, buf.items)) {
        buf.clearRetainingCapacity();
        return buf.appendSlice(arena, incoming);
    }
    if (std.mem.startsWith(u8, buf.items, incoming)) return;
    return buf.appendSlice(arena, incoming);
}

const SseParser = struct {
    arena: std.mem.Allocator,
    limits: SseLimits,
    content: std.ArrayList(u8) = .empty,
    tool_bufs: std.ArrayList(StreamToolCallBuf) = .empty,
    finish_reason: ?[]const u8 = null,
    usage: ?Usage = null,
    delta_ctx: ?*anyopaque,
    on_text_delta: ?*const fn (ctx: ?*anyopaque, text: []const u8) void,

    fn handlePayload(self: *SseParser, payload: []const u8) !void {
        // 每块 JSON 用独立 arena 解析，解析完即释放，避免长流累积。
        // 用独立 page_allocator arena（不挂在 self.arena 上）：
        // 挂在外层 arena 上 deinit 不会归还内存，中间块会累积到整轮结束。
        var chunk_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer chunk_arena.deinit();

        const parsed = std.json.parseFromSlice(SseChunk, chunk_arena.allocator(), payload, .{
            .ignore_unknown_fields = true,
        }) catch return error.InvalidSseChunk;

        if (parsed.value.@"error" != null) return error.UpstreamError;
        // usage 块 choices 为空但不是垃圾：记下来给 meter。
        // 有些端点在普通块里也带 usage，以最后一次为准。
        if (parsed.value.usage) |u| self.usage = u;
        if (parsed.value.choices.len == 0) return;
        const choice = parsed.value.choices[0];
        if (choice.finish_reason) |fr| {
            self.finish_reason = try self.arena.dupe(u8, fr);
        }

        if (choice.delta.content) |text| {
            if (self.content.items.len + text.len > self.limits.max_content_bytes)
                return error.ResponseTooLarge;
            try self.content.appendSlice(self.arena, text);
            if (self.on_text_delta) |cb| cb(self.delta_ctx, text);
        }
        if (choice.delta.tool_calls) |calls| {
            for (calls) |tc| {
                if (tc.index >= self.limits.max_tool_calls)
                    return error.ToolCallIndexTooLarge;
                while (self.tool_bufs.items.len <= tc.index) {
                    try self.tool_bufs.append(self.arena, .{});
                }
                const slot = &self.tool_bufs.items[tc.index];
                if (tc.id) |id| try mergeIdName(self.arena, &slot.id, id);
                if (tc.function) |f| {
                    if (f.name) |n| try mergeIdName(self.arena, &slot.name, n);
                    if (f.arguments) |a| {
                        if (slot.args.items.len + a.len > self.limits.max_args_bytes)
                            return error.ResponseTooLarge;
                        try slot.args.appendSlice(self.arena, a);
                    }
                }
            }
        }
    }

    fn finish(self: *SseParser) !AssistantTurn {
        var calls: std.ArrayList(ToolCall) = .empty;
        for (self.tool_bufs.items) |b| {
            // index 跳号留下的全空槽位跳过；半截槽位（有 args 没 id/name）
            // 是协议错误，报错而不是造一个空 id 调用去执行。
            if (b.id.items.len == 0 and b.name.items.len == 0 and b.args.items.len == 0)
                continue;
            if (b.id.items.len == 0 or b.name.items.len == 0)
                return error.InvalidToolCall;
            try calls.append(self.arena, .{
                .id = b.id.items,
                .name = b.name.items,
                .arguments_json = b.args.items,
            });
        }
        return .{
            .content = self.content.items,
            .tool_calls = calls.items,
            .finish_reason = self.finish_reason,
            .usage = self.usage,
        };
    }
};

/// 解析 OpenAI-compatible SSE 流。支持多行 data:（按 SSE 规范在空行
/// 处合并派发）、CRLF、首行 BOM、注释行；长行走可扩容读取。
pub fn parseSseStream(
    arena: std.mem.Allocator,
    reader: *Io.Reader,
    limits: SseLimits,
    delta_ctx: ?*anyopaque,
    on_text_delta: ?*const fn (ctx: ?*anyopaque, text: []const u8) void,
) !AssistantTurn {
    var parser: SseParser = .{
        .arena = arena,
        .limits = limits,
        .delta_ctx = delta_ctx,
        .on_text_delta = on_text_delta,
    };
    var data_buf: std.ArrayList(u8) = .empty;
    var first_line = true;

    while (try readLineAlloc(arena, reader, limits.max_line_bytes)) |raw| {
        var line = std.mem.trimEnd(u8, raw, "\r");
        if (first_line) {
            first_line = false;
            if (std.mem.startsWith(u8, line, "\xef\xbb\xbf")) line = line[3..];
        }
        if (line.len == 0) {
            // 空行 = 一个 SSE 事件结束，派发累积的 data。
            if (data_buf.items.len > 0) {
                const payload = std.mem.trim(u8, data_buf.items, " \t");
                if (std.mem.eql(u8, payload, "[DONE]")) return parser.finish();
                try parser.handlePayload(payload);
                data_buf.clearRetainingCapacity();
            }
            continue;
        }
        if (line[0] == ':') continue; // 注释/keepalive
        if (std.mem.startsWith(u8, line, "data:")) {
            const piece = std.mem.trimStart(u8, line["data:".len..], " ");
            if (data_buf.items.len > 0) try data_buf.append(arena, '\n');
            if (data_buf.items.len + piece.len > limits.max_line_bytes)
                return error.LineTooLong;
            try data_buf.appendSlice(arena, piece);
            // [DONE] 立即结束；其余 data 先缓冲，靠空行或 EOF 统一派发，
            // 避免把 SSE 规范允许的多行 data 拆碎。
            if (std.mem.eql(u8, std.mem.trim(u8, data_buf.items, " \t"), "[DONE]"))
                return parser.finish();
        }
        // event:/id:/retry: 等字段忽略。
    }
    // EOF 时派发残余 data（服务端没发 [DONE] 就关连接的情况）。
    if (data_buf.items.len > 0) {
        const payload = std.mem.trim(u8, data_buf.items, " \t");
        if (!std.mem.eql(u8, payload, "[DONE]")) try parser.handlePayload(payload);
    }
    return parser.finish();
}

// ===========================================================================
// 4. OpenAI-compatible Provider（请求体真正带 tools）
// ===========================================================================

/// 构造 chat/completions 请求体。纯函数，可直接单测。
/// tools 为空时不发 tools 字段（纯聊天）；非空时每个工具的
/// parameters_json 必须是 JSON 对象原文，校验后原样嵌入。
pub fn buildRequestBody(
    arena: std.mem.Allocator,
    model: []const u8,
    messages: []const Message,
    tools: []const Tool,
) ![]u8 {
    for (tools) |t| {
        // 仅校验 schema 为 JSON 对象，结果分配在调用方 arena 上故不单独 deinit
        const schema = std.json.parseFromSlice(std.json.Value, arena, t.parameters_json, .{}) catch
            return error.InvalidToolSchema;
        if (schema.value != .object) return error.InvalidToolSchema;
    }

    var aw: Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &aw.writer };
    try jw.beginObject();
    try jw.objectField("model");
    try jw.write(model);
    try jw.objectField("stream");
    try jw.write(true);
    // 不带 include_usage，流末尾就没有 usage 块，meter 只能显示 ?。
    // 个别兼容端点不认 stream_options 会 400——真撞上再做成可关选项。
    try jw.objectField("stream_options");
    try jw.beginObject();
    try jw.objectField("include_usage");
    try jw.write(true);
    try jw.endObject();
    try jw.objectField("messages");
    try jw.beginArray();
    for (messages) |m| {
        try jw.beginObject();
        try jw.objectField("role");
        try jw.write(@tagName(m.role));
        // 带 tool_calls 的 assistant 消息 content 可以为空字符串；
        // 部分兼容端点要求此时 content 为 null，这里统一发字符串，
        // 主流端点（OpenAI/Ollama/vLLM）都接受。
        try jw.objectField("content");
        try jw.write(m.content);
        if (m.tool_call_id) |id| {
            try jw.objectField("tool_call_id");
            try jw.write(id);
        }
        if (m.tool_calls.len > 0) {
            try jw.objectField("tool_calls");
            try jw.beginArray();
            for (m.tool_calls) |tc| {
                try jw.beginObject();
                try jw.objectField("id");
                try jw.write(tc.id);
                try jw.objectField("type");
                try jw.write("function");
                try jw.objectField("function");
                try jw.beginObject();
                try jw.objectField("name");
                try jw.write(tc.name);
                try jw.objectField("arguments");
                try jw.write(tc.arguments_json);
                try jw.endObject();
                try jw.endObject();
            }
            try jw.endArray();
        }
        try jw.endObject();
    }
    try jw.endArray();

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
    try jw.endObject();
    return aw.written();
}

fn isLoopbackUrl(url: []const u8) bool {
    const uri = std.Uri.parse(url) catch return false;
    const host = if (uri.host) |h| switch (h) {
        .raw => |s| s,
        .percent_encoded => |s| s,
    } else return false;
    return std.mem.eql(u8, host, "localhost") or
        std.mem.eql(u8, host, "127.0.0.1") or
        std.mem.eql(u8, host, "::1") or
        std.mem.eql(u8, host, "[::1]");
}

pub const OpenAiProvider = struct {
    client: *std.http.Client,
    url: []const u8,
    api_key: []const u8,
    model: []const u8,
    limits: SseLimits = .{},
    /// 最近一次非 200 响应的状态与响应体（截断保存，供调用方排查
    /// 401/429/500，不要全压成同一个无信息错误）。
    last_status: ?std.http.Status = null,
    last_error_body: []const u8 = "",

    fn completeImpl(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        messages: []const Message,
        tools: []const Tool,
    ) !AssistantTurn {
        const self: *OpenAiProvider = @ptrCast(@alignCast(ctx));

        // 明文 http + 非本机地址 + 有 API key = 密钥裸奔，直接拒绝。
        // 本地 Ollama/vLLM/mock 走 127.0.0.1 不受影响。
        if (std.mem.startsWith(u8, self.url, "http://") and
            self.api_key.len > 0 and !isLoopbackUrl(self.url))
            return error.InsecureHttpUrl;

        const body = try buildRequestBody(arena, self.model, messages, tools);
        const auth = try arena.print("Bearer {s}", .{self.api_key});
        const uri = try std.Uri.parse(self.url);
        var req = try self.client.request(.POST, uri, .{
            .extra_headers = &.{
                .{ .name = "content-type", .value = "application/json" },
                .{ .name = "authorization", .value = auth },
            },
        });
        defer req.deinit();

        try req.sendBodyComplete(body);
        var redirect_buf: [1024]u8 = undefined;
        var res = try req.receiveHead(&redirect_buf);
        self.last_status = res.head.status;

        var transfer_buf: [4096]u8 = undefined;
        if (res.head.status != .ok) {
            const reader = res.reader(&transfer_buf);
            self.last_error_body = reader.allocRemaining(arena, .limited(8192)) catch "";
            return error.UpstreamHttpError;
        }
        return parseSseStream(arena, res.reader(&transfer_buf), self.limits, null, null);
    }

    pub fn provider(self: *OpenAiProvider) Provider {
        return .{ .ctx = self, .complete_fn = completeImpl };
    }
};

// ===========================================================================
// 5. 工作区工具：read/write/edit 是路径沙箱，bash 不是
// ===========================================================================

/// bash 执行前确认回调。返回 false = 不执行。
/// 没有 approver 时 bash 一律拒绝——默认拒绝，显式放行。
pub const Approver = struct {
    ctx: *anyopaque,
    approve_fn: *const fn (ctx: *anyopaque, command: []const u8) bool,

    pub fn approve(self: Approver, command: []const u8) bool {
        return self.approve_fn(self.ctx, command);
    }
};

fn isSensitiveSegment(seg: []const u8) bool {
    // .git 里有仓库全部历史与配置，.env 里通常是密钥：
    // 即使在工作区内也不许模型读/写。bash 不受此限（它本来就
    // 不受沙箱限），所以 bash 的确认环节更不能省。
    return std.mem.eql(u8, seg, ".git") or
        std.mem.eql(u8, seg, ".env") or
        std.mem.startsWith(u8, seg, ".env.");
}

/// 路径沙箱校验：只接受工作区内的相对路径。
/// 拒绝绝对路径、空段、`.`、`..`、反斜杠、空字节、敏感段。
/// 注意它只做词法校验；符号链接逃逸靠打开时的 resolve_beneath
/// （平台不支持时该选项被忽略，是已知残余风险，见 write/edit 说明）。
pub fn safeWorkspacePath(raw: []const u8) ?[]const u8 {
    if (raw.len == 0 or path.isAbsolute(raw)) return null;
    if (std.mem.findScalar(u8, raw, 0) != null) return null;
    if (std.mem.findScalar(u8, raw, '\\') != null) return null;
    var it = std.mem.splitScalar(u8, raw, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, ".."))
            return null;
        if (isSensitiveSegment(seg)) return null;
    }
    return raw;
}

/// 子进程环境白名单：只透传这些变量，其余（*_KEY/*_TOKEN/*_SECRET
/// 以及一切没列出的）一律不进子进程。白名单比黑名单可靠——
/// 你永远列不全密钥变量的名字。
const env_whitelist = [_][]const u8{
    "PATH", "HOME", "LANG", "LC_ALL", "TERM", "USER", "SHELL", "TMPDIR", "TZ",
};

pub const WorkspaceTools = struct {
    io: Io,
    root: Io.Dir,
    /// bash 确认回调；null = bash 永远拒绝执行。
    approver: ?Approver = null,
    /// 父进程环境（用于白名单过滤）；null = 只给默认 PATH。
    parent_environ: ?*const std.process.Environ.Map = null,
    max_file_bytes: usize = 1024 * 1024,
    max_cmd_bytes: usize = 64 * 1024,
    shell_timeout_ms: u64 = 30_000,

    fn readFile(self: *WorkspaceTools, arena: std.mem.Allocator, rel: []const u8) ![]u8 {
        const file = try self.root.openFile(self.io, rel, .{ .resolve_beneath = true });
        defer file.close(self.io);
        var rbuf: [4096]u8 = undefined;
        var fr = file.reader(self.io, &rbuf);
        return fr.interface.allocRemaining(arena, .limited(self.max_file_bytes + 1)) catch |err| switch (err) {
            error.StreamTooLong => error.FileTooLarge,
            else => |e| e,
        };
    }

    /// 原子写：父目录不存在则创建。已有文件先用 resolve_beneath
    /// 打开校验一次（挡已存在的符号链接逃逸，平台支持时），并保留
    /// 原权限位（否则编辑脚本会把可执行位弄丢）。
    /// 已知限制：createFileAtomic 本身没有 resolve_beneath 选项，
    /// 校验与 replace 之间有 TOCTOU 窗口，父目录是符号链接时
    /// 也挡不住——这是当前 std API 下的残余风险，不要假装不存在。
    fn writeAtomic(self: *WorkspaceTools, rel: []const u8, data: []const u8) !void {
        if (path.dirname(rel)) |dir| try self.root.createDirPath(self.io, dir);

        var permissions: Io.File.Permissions = .default_file;
        if (self.root.openFile(self.io, rel, .{ .resolve_beneath = true })) |existing| {
            defer existing.close(self.io);
            if (existing.stat(self.io)) |st| permissions = st.permissions else |_| {}
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }

        var af = try self.root.createFileAtomic(self.io, rel, .{
            .replace = true,
            .permissions = permissions,
        });
        defer af.deinit(self.io);
        try af.file.writeStreamingAll(self.io, data);
        try af.replace(self.io);
    }

    pub fn read(self: *WorkspaceTools, arena: std.mem.Allocator, args_json: []const u8) ![]const u8 {
        const Args = struct { path: []const u8 };
        const parsed = try std.json.parseFromSlice(Args, arena, args_json, .{ .ignore_unknown_fields = true });
        const rel = safeWorkspacePath(parsed.value.path) orelse return error.PathOutsideWorkspace;
        return self.readFile(arena, rel);
    }

    pub fn write(self: *WorkspaceTools, arena: std.mem.Allocator, args_json: []const u8) ![]const u8 {
        const Args = struct { path: []const u8, content: []const u8 };
        const parsed = try std.json.parseFromSlice(Args, arena, args_json, .{ .ignore_unknown_fields = true });
        if (parsed.value.content.len > self.max_file_bytes) return error.FileTooLarge;
        const rel = safeWorkspacePath(parsed.value.path) orelse return error.PathOutsideWorkspace;
        try self.writeAtomic(rel, parsed.value.content);
        return arena.print("wrote {s} ({d} bytes)", .{ rel, parsed.value.content.len });
    }

    pub fn edit(self: *WorkspaceTools, arena: std.mem.Allocator, args_json: []const u8) ![]const u8 {
        const Args = struct { path: []const u8, old: []const u8, new: []const u8 };
        const parsed = try std.json.parseFromSlice(Args, arena, args_json, .{ .ignore_unknown_fields = true });
        const old = parsed.value.old;
        if (old.len == 0) return error.EmptySearch;
        const rel = safeWorkspacePath(parsed.value.path) orelse return error.PathOutsideWorkspace;
        const orig = try self.readFile(arena, rel);

        // 数出现次数时按 1 字节步进，算上重叠出现：
        // old="aa"、原文 "aaa" 是出现 2 次（位置 0 和 1），
        // 如果从 first+len 后找会漏掉重叠匹配、误判唯一。
        var count: usize = 0;
        var first: usize = 0;
        var i: usize = 0;
        while (std.mem.findPos(u8, orig, i, old)) |pos| {
            if (count == 0) first = pos;
            count += 1;
            if (count > 1) return error.AmbiguousMatch;
            i = pos + 1;
        }
        if (count == 0) return error.TextNotFound;

        const updated = try std.mem.concat(arena, u8, &.{
            orig[0..first],
            parsed.value.new,
            orig[first + old.len ..],
        });
        try self.writeAtomic(rel, updated);
        return arena.print("edited {s}", .{rel});
    }

    /// bash 不是沙箱：以你的全部权限执行。防线只有三道——
    /// ① approver 确认（无 approver 直接拒绝）；② 超时 kill；
    /// ③ 环境白名单（密钥不进子进程）+ 输出上限 + cwd 在工作区。
    /// 它跑的是 POSIX sh 不是 bash，bash 专属语法会失败，描述里写清。
    pub fn bash(self: *WorkspaceTools, arena: std.mem.Allocator, args_json: []const u8) ![]const u8 {
        const Args = struct { command: []const u8 };
        const parsed = try std.json.parseFromSlice(Args, arena, args_json, .{ .ignore_unknown_fields = true });
        const command = parsed.value.command;

        const approver = self.approver orelse return error.CommandNotApproved;
        if (!approver.approve(command)) return error.CommandNotApproved;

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
            // 超时后子进程已被 kill（process.run 内部 defer kill）。
            // 代价：已产生的部分输出拿不回来，如实告诉模型。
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
        const code: i32 = switch (res.term) {
            .exited => |c| c,
            else => -1,
        };
        return arena.print("exit={d}\nstdout:\n{s}\nstderr:\n{s}", .{ code, res.stdout, res.stderr });
    }

    fn toolRead(ctx: *anyopaque, arena: std.mem.Allocator, args: []const u8) ![]const u8 {
        const self: *WorkspaceTools = @ptrCast(@alignCast(ctx));
        return self.read(arena, args);
    }
    fn toolWrite(ctx: *anyopaque, arena: std.mem.Allocator, args: []const u8) ![]const u8 {
        const self: *WorkspaceTools = @ptrCast(@alignCast(ctx));
        return self.write(arena, args);
    }
    fn toolEdit(ctx: *anyopaque, arena: std.mem.Allocator, args: []const u8) ![]const u8 {
        const self: *WorkspaceTools = @ptrCast(@alignCast(ctx));
        return self.edit(arena, args);
    }
    fn toolBash(ctx: *anyopaque, arena: std.mem.Allocator, args: []const u8) ![]const u8 {
        const self: *WorkspaceTools = @ptrCast(@alignCast(ctx));
        return self.bash(arena, args);
    }

    pub fn asTools(self: *WorkspaceTools) [4]Tool {
        return .{
            .{
                .name = "read",
                .description = "Read a UTF-8 text file inside the workspace. Path must be relative and stay inside the workspace; .git/.env are refused.",
                .parameters_json = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}},\"required\":[\"path\"]}",
                .ctx = self,
                .execute_fn = toolRead,
            },
            .{
                .name = "write",
                .description = "Write (create or overwrite) a text file inside the workspace, creating parent directories. Atomic replace.",
                .parameters_json = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"content\":{\"type\":\"string\"}},\"required\":[\"path\",\"content\"]}",
                .ctx = self,
                .execute_fn = toolWrite,
            },
            .{
                .name = "edit",
                .description = "Replace the single exact occurrence of `old` with `new` in a workspace file. Fails if `old` occurs 0 or more than 1 times (counting overlaps).",
                .parameters_json = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"old\":{\"type\":\"string\"},\"new\":{\"type\":\"string\"}},\"required\":[\"path\",\"old\",\"new\"]}",
                .ctx = self,
                .execute_fn = toolEdit,
            },
            .{
                .name = "bash",
                .description = "Run a POSIX sh command with the user's full permissions (NOT sandboxed; cwd starts in the workspace). Requires user approval; has a timeout and an environment whitelist.",
                .parameters_json = "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\"}},\"required\":[\"command\"]}",
                .ctx = self,
                .execute_fn = toolBash,
            },
        };
    }
};

// ===========================================================================
// 6. JSONL 会话：append-only + 尾行修复
// ===========================================================================

pub const SessionLimits = struct {
    max_line_bytes: usize = 16 * 1024 * 1024,
    max_file_bytes: usize = 64 * 1024 * 1024,
};

const ParsedSession = struct {
    messages: std.ArrayList(Message),
    /// 有效内容结束位置（不含半截尾行）。open 时据此截断修复。
    valid_len: usize,
    /// 末尾有无换行结尾的半截行（崩溃残留）。
    truncated_tail: bool,
    /// 最后一行完整但缺换行符，追加前需要先补一个。
    missing_final_newline: bool,
};

/// 解析整份 JSONL。规则：
/// - 中间行损坏 → error.CorruptSessionLine，绝不静默丢
///   （丢一条 tool 结果会造出孤儿 tool_calls，恢复后 API 直接 400；
///   丢 user 消息则对话悄悄变义）。
/// - 只有最后一行、且没有换行结尾时，才容忍它解析失败
///   （那是崩溃写一半的残行）；完整但缺换行的最后一行正常接受。
fn parseSessionBytes(arena: std.mem.Allocator, bytes: []const u8, limits: SessionLimits) !ParsedSession {
    var result: ParsedSession = .{
        .messages = .empty,
        .valid_len = 0,
        .truncated_tail = false,
        .missing_final_newline = false,
    };
    var pos: usize = 0;
    while (pos < bytes.len) {
        const nl = std.mem.findScalarPos(u8, bytes, pos, '\n');
        const line_end = nl orelse bytes.len;
        const has_newline = nl != null;
        const line = std.mem.trim(u8, bytes[pos..line_end], " \t\r");
        if (line.len > limits.max_line_bytes) return error.LineTooLong;
        if (line.len > 0) {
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
            try result.messages.append(arena, parsed.value);
        }
        result.valid_len = if (has_newline) line_end + 1 else line_end;
        result.missing_final_newline = !has_newline and line.len > 0;
        pos = if (has_newline) line_end + 1 else bytes.len;
    }
    return result;
}

/// 文件版会话存储。open 时做三件事：以 0600 权限创建/打开
/// （会话里可能有工具输出和文件内容，别让同机其他用户读）、
/// 拿排他锁（双进程同开一个会话会交错写坏）、修复尾行
/// （截断半截残行 / 给完整末行补换行）。
/// append 是单次定位写 + 可选 sync：flush 只交 OS，sync 才落盘；
/// sync_on_append 默认关（每条都 sync 慢），要抗断电就打开。
/// 注意 sync 只保证文件内容落盘，目录项耐久还需同步父目录，
/// std.Io 未暴露 Dir.sync，这里不假装做到。
pub const SessionStore = struct {
    io: Io,
    dir: Io.Dir,
    file_path: []const u8,
    file: Io.File,
    end_offset: u64,
    sync_on_append: bool = false,
    limits: SessionLimits = .{},

    pub fn open(
        arena: std.mem.Allocator,
        io: Io,
        dir: Io.Dir,
        file_path: []const u8,
        limits: SessionLimits,
    ) !SessionStore {
        const permissions: Io.File.Permissions = if (@import("builtin").os.tag == .windows)
            .default_file
        else
            @fromBackingInt(0o600);
        const file = try dir.createFile(io, file_path, .{
            .read = true,
            .truncate = false,
            .permissions = permissions,
        });
        errdefer file.close(io);
        // 已存在的文件创建时权限参数不生效，显式收紧一次（POSIX）。
        if (@import("builtin").os.tag != .windows) {
            file.setPermissions(io, permissions) catch {};
        }
        if (!try file.tryLock(io, .exclusive)) return error.SessionLocked;
        errdefer file.unlock(io);

        const bytes = dir.readFileAlloc(io, file_path, arena, .limited(limits.max_file_bytes)) catch |err| switch (err) {
            error.StreamTooLong => return error.SessionTooLarge,
            else => |e| return e,
        };
        const parsed = try parseSessionBytes(arena, bytes, limits);

        var end_offset: u64 = @intCast(parsed.valid_len);
        if (parsed.truncated_tail) {
            try file.setLength(io, end_offset);
        } else if (parsed.missing_final_newline) {
            try file.writePositionalAll(io, "\n", end_offset);
            end_offset += 1;
        }

        return .{
            .io = io,
            .dir = dir,
            .file_path = file_path,
            .file = file,
            .end_offset = end_offset,
            .limits = limits,
        };
    }

    pub fn close(self: *SessionStore) void {
        self.file.unlock(self.io);
        self.file.close(self.io);
    }

    pub fn appendMessage(self: *SessionStore, arena: std.mem.Allocator, msg: Message) !void {
        var aw: Io.Writer.Allocating = .init(arena);
        try std.json.Stringify.value(msg, .{}, &aw.writer);
        try aw.writer.writeByte('\n');
        const line = aw.written();
        try self.file.writePositionalAll(self.io, line, self.end_offset);
        self.end_offset += line.len;
        if (self.sync_on_append) try self.file.sync(self.io);
    }

    pub fn loadMessages(self: *SessionStore, arena: std.mem.Allocator) !std.ArrayList(Message) {
        const bytes = try self.dir.readFileAlloc(
            self.io,
            self.file_path,
            arena,
            .limited(self.limits.max_file_bytes),
        );
        const parsed = try parseSessionBytes(arena, bytes, self.limits);
        return parsed.messages;
    }
};

// ===========================================================================
// 6.5 薄 CLI 外壳：流式 ANSI 渲染、交互确认与分层 Arena REPL
// ===========================================================================

pub const CliError = error{
    UnknownArg,
    MissingValue,
    InvalidPromptMode,
    InvalidNumber,
    MissingConfig,
};

pub const CliConfig = struct {
    base_url: []const u8 = "",
    api_key: []const u8 = "",
    model: []const u8 = "",
    session_path: ?[]const u8 = null,
    prompt_mode: PromptMode = .full,
    no_color: bool = false,
    loop_cfg: LoopConfig = .{},
};

/// 仅当输出是 TTY 且未设置非空 NO_COLOR 环境变量时才输出 ANSI 转义码，
/// 避免管道/重定向到日志时混进控制字符。
pub fn shouldUseColor(is_tty: bool, no_color_env: ?[]const u8) bool {
    if (!is_tty) return false;
    if (no_color_env) |v| return v.len == 0;
    return true;
}

/// 从环境变量取默认值，再用 CLI 参数覆盖。
/// 传入的 args 不含 argv[0]（即传入 args[1..]）。
pub fn parseCliArgs(args: []const []const u8, env: *const std.process.Environ.Map) CliError!CliConfig {
    var cfg: CliConfig = .{
        .base_url = env.get("OPENAI_BASE_URL") orelse "",
        .api_key = env.get("OPENAI_API_KEY") orelse "",
        .model = env.get("OPENAI_MODEL") orelse "",
        .no_color = if (env.get("NO_COLOR")) |v| v.len > 0 else false,
    };

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--no-color")) {
            cfg.no_color = true;
        } else if (std.mem.eql(u8, arg, "--session")) {
            i += 1;
            if (i >= args.len or args[i].len == 0) return error.MissingValue;
            cfg.session_path = args[i];
        } else if (std.mem.startsWith(u8, arg, "--session=")) {
            const v = arg["--session=".len..];
            if (v.len == 0) return error.MissingValue;
            cfg.session_path = v;
        } else if (std.mem.startsWith(u8, arg, "--model=")) {
            const v = arg["--model=".len..];
            if (v.len == 0) return error.MissingValue;
            cfg.model = v;
        } else if (std.mem.startsWith(u8, arg, "--base-url=")) {
            const v = arg["--base-url=".len..];
            if (v.len == 0) return error.MissingValue;
            cfg.base_url = v;
        } else if (std.mem.startsWith(u8, arg, "--prompt-mode=")) {
            const v = arg["--prompt-mode=".len..];
            if (std.mem.eql(u8, v, "full")) {
                cfg.prompt_mode = .full;
            } else if (std.mem.eql(u8, v, "minimal")) {
                cfg.prompt_mode = .minimal;
            } else {
                return error.InvalidPromptMode;
            }
        } else if (std.mem.startsWith(u8, arg, "--max-steps=")) {
            const v = arg["--max-steps=".len..];
            const n = std.fmt.parseUnsigned(usize, v, 10) catch return error.InvalidNumber;
            if (n == 0) return error.InvalidNumber;
            cfg.loop_cfg.max_steps = n;
        } else if (std.mem.startsWith(u8, arg, "--prompt-price=")) {
            const v = arg["--prompt-price=".len..];
            cfg.loop_cfg.prompt_price_per_million = std.fmt.parseFloat(f64, v) catch return error.InvalidNumber;
        } else if (std.mem.startsWith(u8, arg, "--completion-price=")) {
            const v = arg["--completion-price=".len..];
            cfg.loop_cfg.completion_price_per_million = std.fmt.parseFloat(f64, v) catch return error.InvalidNumber;
        } else {
            return error.UnknownArg;
        }
    }
    return cfg;
}

const ansi_reset = "\x1b[0m";
const ansi_dim = "\x1b[2m";
const ansi_bold_yellow = "\x1b[1;33m";
const ansi_cyan = "\x1b[36m";
const ansi_green = "\x1b[32m";
const ansi_red = "\x1b[31m";
const ansi_yellow = "\x1b[33m";

fn previewOneLine(s: []const u8, max_len: usize) []const u8 {
    const end = std.mem.findScalar(u8, s, '\n') orelse s.len;
    const line = std.mem.trimEnd(u8, s[0..end], "\r");
    return line[0..@min(line.len, max_len)];
}

/// 轻量行内 ANSI 渲染器（非全屏、不吞滚屏历史）。
/// 只依赖 *Io.Writer，方便用内存流直接跑单测。
pub const TerminalRenderer = struct {
    out: *Io.Writer,
    use_color: bool = false,

    fn styled(self: *TerminalRenderer, code: []const u8, text: []const u8) void {
        if (self.use_color) self.out.writeAll(code) catch return;
        self.out.writeAll(text) catch return;
        if (self.use_color) self.out.writeAll(ansi_reset) catch return;
    }

    pub fn printPrompt(self: *TerminalRenderer) void {
        self.styled(ansi_bold_yellow, "> ");
        self.out.flush() catch {};
    }

    pub fn printError(self: *TerminalRenderer, err: anyerror) void {
        self.styled(ansi_red, "[error] ");
        self.out.print("{t}\n", .{err}) catch {};
        self.out.flush() catch {};
    }

    pub fn render(self: *TerminalRenderer, ev: Event) void {
        switch (ev) {
            .assistant_text => |text| {
                self.out.writeAll(text) catch return;
                if (text.len == 0 or text[text.len - 1] != '\n') {
                    self.out.writeByte('\n') catch return;
                }
                self.out.flush() catch {};
            },
            .tool_start => |call| {
                const args_preview = previewOneLine(call.arguments_json, 80);
                self.styled(ansi_cyan, "[tool] ");
                self.out.print("{s}", .{call.name}) catch return;
                if (args_preview.len > 0) {
                    if (self.use_color) self.out.writeAll(ansi_dim) catch return;
                    self.out.print(" {s}", .{args_preview}) catch return;
                    if (self.use_color) self.out.writeAll(ansi_reset) catch return;
                }
                self.out.writeByte('\n') catch return;
                self.out.flush() catch {};
            },
            .tool_done => |done| {
                if (done.is_error) {
                    self.styled(ansi_red, "  -> err: ");
                    self.out.print("{s}\n", .{previewOneLine(done.output, 120)}) catch return;
                } else {
                    self.styled(ansi_green, "  -> ok ");
                    self.out.print("({d}B)\n", .{done.output.len}) catch return;
                }
                self.out.flush() catch {};
            },
            .turn_limit => |n| {
                self.styled(ansi_yellow, "[limit] ");
                self.out.print("reached max_steps={d}\n", .{n}) catch return;
                self.out.flush() catch {};
            },
            .meter_update => |m| {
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

/// 交互式 bash 确认器：仅显式输入 y / yes（忽略大小写）才放行；
/// 空回车、EOF、n/no 或任何读错误一律拒绝（fail-closed）。
pub const PromptApprover = struct {
    in: *Io.Reader,
    out: *Io.Writer,
    use_color: bool = false,

    fn approveImpl(ctx: *anyopaque, command: []const u8) bool {
        const self: *PromptApprover = @ptrCast(@alignCast(ctx));
        if (self.use_color) self.out.writeAll(ansi_bold_yellow) catch return false;
        self.out.writeAll("[bash?] ") catch return false;
        if (self.use_color) self.out.writeAll(ansi_reset) catch return false;
        self.out.print("{s}\nAllow command? [y/N] ", .{command}) catch return false;
        self.out.flush() catch return false;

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

/// 把本轮 scratch Arena 里产生的 Message 深拷贝到长期 history Arena，
/// 之后就可以放心 reset scratch Arena，不会留下悬垂切片。
fn cloneMessage(dst: std.mem.Allocator, msg: Message) !Message {
    const content = try dst.dupe(u8, msg.content);
    const tool_call_id = if (msg.tool_call_id) |id| try dst.dupe(u8, id) else null;
    const calls = if (msg.tool_calls.len > 0) blk: {
        const out = try dst.alloc(ToolCall, msg.tool_calls.len);
        for (msg.tool_calls, 0..) |tc, idx| {
            out[idx] = .{
                .id = try dst.dupe(u8, tc.id),
                .name = try dst.dupe(u8, tc.name),
                .arguments_json = try dst.dupe(u8, tc.arguments_json),
            };
        }
        break :blk out;
    } else &.{};
    return .{
        .role = msg.role,
        .content = content,
        .tool_calls = calls,
        .tool_call_id = tool_call_id,
    };
}

/// 分层 Arena REPL：
/// - history_arena 只存放跨轮留存的 messages；
/// - scratch_state 承载单轮输入、HTTP/SSE、工具输出，每轮结束 reset(.retain_capacity)。
pub fn runRepl(
    history_arena: std.mem.Allocator,
    scratch_state: *std.heap.ArenaAllocator,
    in: *Io.Reader,
    renderer: *TerminalRenderer,
    provider: Provider,
    tools: []const Tool,
    messages: *std.ArrayList(Message),
    store: ?*SessionStore,
    cfg: LoopConfig,
) !void {
    while (true) {
        defer _ = scratch_state.reset(.retain_capacity);
        const scratch = scratch_state.allocator();

        renderer.printPrompt();
        const raw = (try readLineAlloc(scratch, in, 64 * 1024)) orelse return;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        if (std.mem.eql(u8, line, "/quit") or
            std.mem.eql(u8, line, "/exit") or
            std.mem.eql(u8, line, "exit"))
        {
            return;
        }

        const start_len = messages.items.len;
        const user_msg: Message = .{
            .role = .user,
            .content = try history_arena.dupe(u8, line),
        };
        try messages.append(history_arena, user_msg);

        var turn_msgs: std.ArrayList(Message) = .empty;
        try turn_msgs.appendSlice(scratch, messages.items);

        _ = runAgentLoop(
            scratch,
            provider,
            tools,
            &turn_msgs,
            cfg,
            renderer,
            TerminalRenderer.onEvent,
        ) catch |err| {
            // 失败时回滚未完成的 user 消息，避免留下没有回应的半截历史。
            messages.shrinkRetainingCapacity(start_len);
            renderer.printError(err);
            continue;
        };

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
    }
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const proc_arena = init.arena.allocator();

    const raw_args = try init.minimal.args.toSlice(proc_arena);
    var cfg = try parseCliArgs(raw_args[1..], init.environ_map);
    if (cfg.base_url.len == 0 or cfg.model.len == 0) {
        std.debug.print(
            "usage: mini-pi [--session path] [--prompt-mode=full|minimal] [--model=...] [--base-url=...] [--no-color]\n" ++
                "env:   OPENAI_BASE_URL, OPENAI_MODEL, OPENAI_API_KEY, NO_COLOR\n",
            .{},
        );
        return error.MissingConfig;
    }

    const is_tty = Io.File.stdout().isTty(io) catch false;
    const use_color = !cfg.no_color and shouldUseColor(is_tty, init.environ_map.get("NO_COLOR"));

    var in_buf: [4096]u8 = undefined;
    var out_buf: [4096]u8 = undefined;
    var stdin_r = Io.File.stdin().readerStreaming(io, &in_buf);
    var stdout_w = Io.File.stdout().writerStreaming(io, &out_buf);
    defer stdout_w.interface.flush() catch {};

    var renderer: TerminalRenderer = .{ .out = &stdout_w.interface, .use_color = use_color };
    var prompt_approver: PromptApprover = .{
        .in = &stdin_r.interface,
        .out = &stdout_w.interface,
        .use_color = use_color,
    };

    var history_state: std.heap.ArenaAllocator = .init(gpa);
    defer history_state.deinit();
    const history_arena = history_state.allocator();

    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();

    var store_opt: ?SessionStore = null;
    defer if (store_opt) |*s| s.close();

    var messages: std.ArrayList(Message) = .empty;
    if (cfg.session_path) |session_path| {
        const s = try SessionStore.open(history_arena, io, Io.Dir.cwd(), session_path, .{});
        store_opt = s;
        messages = try store_opt.?.loadMessages(history_arena);
    }
    if (messages.items.len == 0) {
        const sys = systemMessage(cfg.prompt_mode);
        try messages.append(history_arena, sys);
        if (store_opt) |*s| {
            try s.appendMessage(scratch_state.allocator(), sys);
            _ = scratch_state.reset(.retain_capacity);
        }
    }

    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var openai: OpenAiProvider = .{
        .client = &client,
        .url = cfg.base_url,
        .api_key = cfg.api_key,
        .model = cfg.model,
    };
    var ws: WorkspaceTools = .{
        .io = io,
        .root = Io.Dir.cwd(),
        .approver = prompt_approver.approver(),
        .parent_environ = init.environ_map,
    };
    const tools = ws.asTools();
    cfg.loop_cfg.io = io;

    try runRepl(
        history_arena,
        &scratch_state,
        &stdin_r.interface,
        &renderer,
        openai.provider(),
        &tools,
        &messages,
        if (store_opt) |*s| s else null,
        cfg.loop_cfg,
    );
}

// ===========================================================================
// 7. 测试
// ===========================================================================

const testing = std.testing;

fn testArena() std.heap.ArenaAllocator {
    return .init(testing.allocator);
}

test "agent loop: multi-turn tool call, tools reach provider" {
    var arena_state = testArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Mock = struct {
        step: usize = 0,
        saw_tools: bool = false,
        fn complete(ctx: *anyopaque, a: std.mem.Allocator, msgs: []const Message, tools: []const Tool) !AssistantTurn {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            // provider 必须拿到工具定义，否则真实请求发不出 tools。
            if (tools.len == 1 and std.mem.eql(u8, tools[0].name, "echo")) self.saw_tools = true;
            defer self.step += 1;
            if (self.step == 0) {
                const calls = try a.dupe(ToolCall, &.{.{
                    .id = "call_1",
                    .name = "echo",
                    .arguments_json = "{\"text\":\"hello\"}",
                }});
                return .{ .content = "checking...", .tool_calls = calls };
            }
            try testing.expectEqual(Role.tool, msgs[msgs.len - 1].role);
            return .{ .content = "done!" };
        }
    };
    const Echo = struct {
        fn run(_: *anyopaque, a: std.mem.Allocator, args: []const u8) ![]const u8 {
            return a.print("echoed:{s}", .{args});
        }
    };
    var mock: Mock = .{};
    var dummy: u8 = 0;
    const tools = [_]Tool{.{
        .name = "echo",
        .description = "echo args",
        .parameters_json = "{\"type\":\"object\"}",
        .ctx = &dummy,
        .execute_fn = Echo.run,
    }};
    var msgs: std.ArrayList(Message) = .empty;
    try msgs.append(arena, .{ .role = .user, .content = "say hello" });
    const res = try runAgentLoop(arena, .{ .ctx = &mock, .complete_fn = Mock.complete }, &tools, &msgs, .{}, null, null);
    try testing.expect(mock.saw_tools);
    try testing.expect(!res.hit_limit);
    try testing.expectEqual(@as(usize, 2), res.turns);
    try testing.expectEqualStrings("done!", res.final_text);
    try testing.expectEqual(@as(usize, 4), msgs.items.len);
}

test "agent loop: invalid turns rejected, history untouched" {
    var arena_state = testArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Cases = struct {
        turn: AssistantTurn,
        expected: anyerror,
    };
    const many = try arena.alloc(ToolCall, 17);
    for (many, 0..) |*c, i| c.* = .{ .id = try arena.print("c{d}", .{i}), .name = "x", .arguments_json = "{}" };
    const cases = [_]Cases{
        .{ .turn = .{ .tool_calls = many }, .expected = error.TooManyToolCalls },
        .{ .turn = .{ .tool_calls = &.{.{ .id = "", .name = "x", .arguments_json = "{}" }} }, .expected = error.InvalidToolCall },
        .{ .turn = .{ .tool_calls = &.{
            .{ .id = "a", .name = "x", .arguments_json = "{}" },
            .{ .id = "a", .name = "y", .arguments_json = "{}" },
        } }, .expected = error.InvalidToolCall },
        .{ .turn = .{ .content = "partial", .finish_reason = "length" }, .expected = error.ResponseTruncated },
        .{ .turn = .{ .finish_reason = "content_filter" }, .expected = error.ContentFiltered },
    };
    for (cases) |case| {
        const Mock = struct {
            turn: AssistantTurn,
            fn complete(ctx: *anyopaque, _: std.mem.Allocator, _: []const Message, _: []const Tool) !AssistantTurn {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                return self.turn;
            }
        };
        var mock: Mock = .{ .turn = case.turn };
        var msgs: std.ArrayList(Message) = .empty;
        try msgs.append(arena, .{ .role = .user, .content = "hi" });
        try testing.expectError(case.expected, runAgentLoop(
            arena,
            .{ .ctx = &mock, .complete_fn = Mock.complete },
            &.{},
            &msgs,
            .{},
            null,
            null,
        ));
        // 校验失败不许往历史里留半截 assistant/tool 消息。
        try testing.expectEqual(@as(usize, 1), msgs.items.len);
    }
}

test "agent loop: provider error leaves history untouched; output truncated" {
    var arena_state = testArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const FailMock = struct {
        fn complete(_: *anyopaque, _: std.mem.Allocator, _: []const Message, _: []const Tool) !AssistantTurn {
            return error.UpstreamError;
        }
    };
    var dummy: u8 = 0;
    var msgs: std.ArrayList(Message) = .empty;
    try msgs.append(arena, .{ .role = .user, .content = "hi" });
    try testing.expectError(error.UpstreamError, runAgentLoop(
        arena,
        .{ .ctx = &dummy, .complete_fn = FailMock.complete },
        &.{},
        &msgs,
        .{},
        null,
        null,
    ));
    try testing.expectEqual(@as(usize, 1), msgs.items.len);

    // 工具输出超限截断 + 未知工具回喂错误而不是中断。
    const Mock = struct {
        step: usize = 0,
        fn complete(ctx: *anyopaque, a: std.mem.Allocator, _: []const Message, _: []const Tool) !AssistantTurn {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            defer self.step += 1;
            if (self.step == 0) {
                const calls = try a.dupe(ToolCall, &.{
                    .{ .id = "1", .name = "big", .arguments_json = "{}" },
                    .{ .id = "2", .name = "nope", .arguments_json = "{}" },
                });
                return .{ .tool_calls = calls };
            }
            return .{ .content = "ok" };
        }
    };
    const Big = struct {
        fn run(_: *anyopaque, a: std.mem.Allocator, _: []const u8) ![]const u8 {
            return a.alloc(u8, 100_000);
        }
    };
    var mock: Mock = .{};
    const tools = [_]Tool{.{
        .name = "big",
        .description = "big output",
        .parameters_json = "{\"type\":\"object\"}",
        .ctx = &dummy,
        .execute_fn = Big.run,
    }};
    const res = try runAgentLoop(arena, .{ .ctx = &mock, .complete_fn = Mock.complete }, &tools, &msgs, .{ .max_tool_output_bytes = 1024 }, null, null);
    try testing.expectEqualStrings("ok", res.final_text);
    try testing.expect(std.mem.find(u8, msgs.items[2].content, "[truncated:") != null);
    try testing.expect(msgs.items[2].content.len < 2048);
    try testing.expect(std.mem.startsWith(u8, msgs.items[3].content, "unknown tool: nope"));
}

test "buildRequestBody: tools with schema embedded" {
    var arena_state = testArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dummy: u8 = 0;
    const Noop = struct {
        fn run(_: *anyopaque, _: std.mem.Allocator, _: []const u8) ![]const u8 {
            return "";
        }
    };
    const tools = [_]Tool{.{
        .name = "read",
        .description = "read file",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}},\"required\":[\"path\"]}",
        .ctx = &dummy,
        .execute_fn = Noop.run,
    }};
    const body = try buildRequestBody(arena, "m", &.{.{ .role = .user, .content = "hi" }}, &tools);
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, body, .{});
    const obj = parsed.value.object;
    const tools_arr = obj.get("tools").?.array;
    try testing.expectEqual(@as(usize, 1), tools_arr.items.len);
    const func = tools_arr.items[0].object.get("function").?.object;
    try testing.expectEqualStrings("read", func.get("name").?.string);
    // parameters 必须是对象本身，不是被引号包住的字符串。
    try testing.expect(func.get("parameters").? == .object);
    try testing.expectEqualStrings("auto", obj.get("tool_choice").?.string);

    const bad = [_]Tool{.{
        .name = "x",
        .description = "x",
        .parameters_json = "not json",
        .ctx = &dummy,
        .execute_fn = Noop.run,
    }};
    try testing.expectError(error.InvalidToolSchema, buildRequestBody(arena, "m", &.{}, &bad));
}

test "sse: reassembly, id/name resend dedupe, multiline data, BOM/CRLF" {
    var arena_state = testArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sse = "\xef\xbb\xbf" ++
        ": keepalive\r\n\r\n" ++
        "data: {\"choices\":[{\"delta\":{\"content\":\"Hi \"}}]}\r\n\r\n" ++
        // 多行 data：一个事件拆两行，空行才派发
        "data: {\"choices\":[{\"delta\":\n" ++
        "data: {\"content\":\"zig\"}}]}\n\n" ++
        // 兼容端点每片重发完整 id/name，不能拼成 call_1call_1 / readread
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"function\":{\"name\":\"read\",\"arguments\":\"\\\"a.txt\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
        "data: [DONE]\n\n";
    var r = Io.Reader.fixed(sse);
    const turn = try parseSseStream(arena, &r, .{}, null, null);
    try testing.expectEqualStrings("Hi zig", turn.content);
    try testing.expectEqual(@as(usize, 1), turn.tool_calls.len);
    try testing.expectEqualStrings("call_1", turn.tool_calls[0].id);
    try testing.expectEqualStrings("read", turn.tool_calls[0].name);
    try testing.expectEqualStrings("{\"path\":\"a.txt\"}", turn.tool_calls[0].arguments_json);
    try testing.expectEqualStrings("tool_calls", turn.finish_reason.?);
}

test "sse: long arguments line through small reader buffer" {
    var arena_state = testArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // arguments 单行 >8KB，reader buffer 只有 256 字节：
    // takeDelimiter 在这里必挂，可扩容读取必须过。
    const big_content = try arena.alloc(u8, 8192);
    @memset(big_content, 'x');
    const sse = try arena.print(
        "data: {{\"choices\":[{{\"delta\":{{\"tool_calls\":[{{\"index\":0,\"id\":\"c1\",\"function\":{{\"name\":\"write\",\"arguments\":\"{{\\\"content\\\":\\\"{s}\\\"}}\"}}}}]}}}}]}}\n\ndata: [DONE]\n\n",
        .{big_content},
    );
    try tmp.dir.writeFile(io, .{ .sub_path = "sse.txt", .data = sse });
    const file = try tmp.dir.openFile(io, "sse.txt", .{});
    defer file.close(io);
    var rbuf: [256]u8 = undefined;
    var fr = file.reader(io, &rbuf);
    const turn = try parseSseStream(arena, &fr.interface, .{}, null, null);
    try testing.expectEqual(@as(usize, 1), turn.tool_calls.len);
    try testing.expect(turn.tool_calls[0].arguments_json.len > 8192);
}

test "sse: index explosion, error chunk, caps rejected" {
    var arena_state = testArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var r1 = Io.Reader.fixed("data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1000000000,\"id\":\"x\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}}]}}]}\n\n");
    try testing.expectError(error.ToolCallIndexTooLarge, parseSseStream(arena, &r1, .{}, null, null));

    var r2 = Io.Reader.fixed("data: {\"error\":{\"message\":\"rate limited\",\"code\":429}}\n\n");
    try testing.expectError(error.UpstreamError, parseSseStream(arena, &r2, .{}, null, null));

    var r3 = Io.Reader.fixed("data: {\"choices\":[{\"delta\":{\"content\":\"0123456789\"}}]}\n\n");
    try testing.expectError(error.ResponseTooLarge, parseSseStream(arena, &r3, .{ .max_content_bytes = 4 }, null, null));

    // 半截槽位（有 arguments 没 id/name）报错，不造空调用。
    var r4 = Io.Reader.fixed("data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"{}\"}}]}}]}\n\n");
    try testing.expectError(error.InvalidToolCall, parseSseStream(arena, &r4, .{}, null, null));
}

test "safeWorkspacePath table" {
    try testing.expect(safeWorkspacePath("a.txt") != null);
    try testing.expect(safeWorkspacePath("src/main.zig") != null);
    try testing.expect(safeWorkspacePath("") == null);
    try testing.expect(safeWorkspacePath("/etc/passwd") == null);
    try testing.expect(safeWorkspacePath("../secret") == null);
    try testing.expect(safeWorkspacePath("a/../../b") == null);
    try testing.expect(safeWorkspacePath("./a.txt") == null);
    try testing.expect(safeWorkspacePath("a//b") == null);
    try testing.expect(safeWorkspacePath("a\\b") == null);
    try testing.expect(safeWorkspacePath(".env") == null);
    try testing.expect(safeWorkspacePath(".env.local") == null);
    try testing.expect(safeWorkspacePath(".git/config") == null);
    try testing.expect(safeWorkspacePath("sub/.git/config") == null);
}

test "tools: write creates parents, read/edit roundtrip, sensitive refused" {
    var arena_state = testArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ws: WorkspaceTools = .{ .io = io, .root = tmp.dir };

    _ = try ws.write(arena, "{\"path\":\"sub/dir/note.txt\",\"content\":\"hello zig\"}");
    try testing.expectEqualStrings("hello zig", try ws.read(arena, "{\"path\":\"sub/dir/note.txt\"}"));
    _ = try ws.edit(arena, "{\"path\":\"sub/dir/note.txt\",\"old\":\"zig\",\"new\":\"mini-pi\"}");
    try testing.expectEqualStrings("hello mini-pi", try ws.read(arena, "{\"path\":\"sub/dir/note.txt\"}"));

    try testing.expectError(error.PathOutsideWorkspace, ws.read(arena, "{\"path\":\"../outside\"}"));
    try testing.expectError(error.PathOutsideWorkspace, ws.write(arena, "{\"path\":\".env\",\"content\":\"x\"}"));
    try testing.expectError(error.PathOutsideWorkspace, ws.read(arena, "{\"path\":\".git/config\"}"));
    try testing.expectError(error.TextNotFound, ws.edit(arena, "{\"path\":\"sub/dir/note.txt\",\"old\":\"nope\",\"new\":\"x\"}"));
}

test "tools: edit overlapping occurrence is ambiguous" {
    var arena_state = testArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ws: WorkspaceTools = .{ .io = io, .root = tmp.dir };

    _ = try ws.write(arena, "{\"path\":\"a.txt\",\"content\":\"aaa\"}");
    // "aa" 在 "aaa" 中重叠出现 2 次，必须报 AmbiguousMatch。
    try testing.expectError(error.AmbiguousMatch, ws.edit(arena, "{\"path\":\"a.txt\",\"old\":\"aa\",\"new\":\"b\"}"));
    try testing.expectEqualStrings("aaa", try ws.read(arena, "{\"path\":\"a.txt\"}"));
}

const TestApprover = struct {
    allow: bool,
    seen: ?[]const u8 = null,
    fn approve(ctx: *anyopaque, command: []const u8) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.seen = command;
        return self.allow;
    }
    fn approver(self: *@This()) Approver {
        return .{ .ctx = self, .approve_fn = approve };
    }
};

test "bash: no approver or denied approver never executes" {
    var arena_state = testArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var ws: WorkspaceTools = .{ .io = io, .root = tmp.dir };
    try testing.expectError(error.CommandNotApproved, ws.bash(arena, "{\"command\":\"touch pwned\"}"));

    var deny: TestApprover = .{ .allow = false };
    ws.approver = deny.approver();
    try testing.expectError(error.CommandNotApproved, ws.bash(arena, "{\"command\":\"touch pwned\"}"));
    // 文件确实没被创建，证明命令没跑。
    try testing.expectError(error.FileNotFound, tmp.dir.openFile(io, "pwned", .{}));
}

test "bash: approved run, env whitelist hides secrets, cwd is workspace" {
    var arena_state = testArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var parent_env = std.process.Environ.Map.init(arena);
    try parent_env.put("PATH", "/usr/local/bin:/usr/bin:/bin");
    try parent_env.put("OPENAI_API_KEY", "sk-secret-should-not-leak");
    try parent_env.put("MY_TOKEN", "tok-secret");
    try parent_env.put("RANDOM_VAR", "not-whitelisted");

    var allow: TestApprover = .{ .allow = true };
    var ws: WorkspaceTools = .{
        .io = io,
        .root = tmp.dir,
        .approver = allow.approver(),
        .parent_environ = &parent_env,
    };
    const out = try ws.bash(arena, "{\"command\":\"echo key=[$OPENAI_API_KEY] tok=[$MY_TOKEN] rnd=[$RANDOM_VAR]; touch marker.txt\"}");
    try testing.expect(std.mem.find(u8, out, "exit=0") != null);
    try testing.expect(std.mem.find(u8, out, "key=[] tok=[] rnd=[]") != null);
    try testing.expect(std.mem.find(u8, out, "sk-secret") == null);
    // cwd 在工作区：marker 建在 tmp 里。
    const marker = try tmp.dir.openFile(io, "marker.txt", .{});
    marker.close(io);
}

test "bash: timeout kills process; output limit enforced" {
    var arena_state = testArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var allow: TestApprover = .{ .allow = true };
    var ws: WorkspaceTools = .{
        .io = io,
        .root = tmp.dir,
        .approver = allow.approver(),
        .shell_timeout_ms = 200,
        .max_cmd_bytes = 1024,
    };
    const start = Io.Clock.Timestamp.now(io, .awake);
    const out = try ws.bash(arena, "{\"command\":\"sleep 5\"}");
    const elapsed_ms = start.untilNow(io).raw.toMilliseconds();
    try testing.expect(std.mem.find(u8, out, "exit=timeout") != null);
    try testing.expect(elapsed_ms < 3000); // 真被 kill 了，不是等满 5 秒

    const out2 = try ws.bash(arena, "{\"command\":\"head -c 100000 /dev/zero | tr '\\\\0' 'x'\"}");
    try testing.expect(std.mem.find(u8, out2, "output-too-large") != null);
}

test "session: append/load roundtrip with content equality" {
    var arena_state = testArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = try SessionStore.open(arena, io, tmp.dir, "session.jsonl", .{});
    try store.appendMessage(arena, .{ .role = .user, .content = "hi" });
    try store.appendMessage(arena, .{
        .role = .assistant,
        .content = "checking",
        .tool_calls = &.{.{ .id = "c1", .name = "read", .arguments_json = "{\"path\":\"a.txt\"}" }},
    });
    try store.appendMessage(arena, .{ .role = .tool, .content = "file body", .tool_call_id = "c1" });
    const loaded = try store.loadMessages(arena);
    store.close();

    try testing.expectEqual(@as(usize, 3), loaded.items.len);
    try testing.expectEqualStrings("hi", loaded.items[0].content);
    try testing.expectEqualStrings("read", loaded.items[1].tool_calls[0].name);
    try testing.expectEqualStrings("{\"path\":\"a.txt\"}", loaded.items[1].tool_calls[0].arguments_json);
    try testing.expectEqualStrings("c1", loaded.items[2].tool_call_id.?);

    if (@import("builtin").os.tag != .windows) {
        const st = try tmp.dir.statFile(io, "session.jsonl", .{});
        try testing.expectEqual(@as(u32, 0o600), @backingInt(st.permissions) & 0o777);
    }
}

test "session: truncated tail repaired before append, replay intact" {
    var arena_state = testArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // 模拟崩溃：两条完整消息 + 半截尾行（无换行）。
    try tmp.dir.writeFile(io, .{
        .sub_path = "s.jsonl",
        .data = "{\"role\":\"user\",\"content\":\"one\"}\n" ++
            "{\"role\":\"assistant\",\"content\":\"two\"}\n" ++
            "{\"role\":\"tool\",\"con",
    });
    var store = try SessionStore.open(arena, io, tmp.dir, "s.jsonl", .{});
    // 恢复后继续追加：新消息不能拼在半截行后面被吞掉。
    try store.appendMessage(arena, .{ .role = .user, .content = "three" });
    const loaded = try store.loadMessages(arena);
    store.close();
    try testing.expectEqual(@as(usize, 3), loaded.items.len);
    try testing.expectEqualStrings("three", loaded.items[2].content);

    // 完整末行缺换行：open 补换行后再追加，同样不能拼行。
    try tmp.dir.writeFile(io, .{
        .sub_path = "s2.jsonl",
        .data = "{\"role\":\"user\",\"content\":\"one\"}",
    });
    var store2 = try SessionStore.open(arena, io, tmp.dir, "s2.jsonl", .{});
    try store2.appendMessage(arena, .{ .role = .assistant, .content = "two" });
    const loaded2 = try store2.loadMessages(arena);
    store2.close();
    try testing.expectEqual(@as(usize, 2), loaded2.items.len);
    try testing.expectEqualStrings("two", loaded2.items[1].content);
}

test "session: corrupt middle line errors; long line loads" {
    var arena_state = testArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{
        .sub_path = "bad.jsonl",
        .data = "{\"role\":\"user\",\"content\":\"one\"}\n" ++
            "this is not json\n" ++
            "{\"role\":\"assistant\",\"content\":\"two\"}\n",
    });
    try testing.expectError(
        error.CorruptSessionLine,
        SessionStore.open(arena, io, tmp.dir, "bad.jsonl", .{}),
    );

    const big = try arena.alloc(u8, 16384);
    @memset(big, 'y');
    var store = try SessionStore.open(arena, io, tmp.dir, "big.jsonl", .{});
    try store.appendMessage(arena, .{ .role = .tool, .content = big, .tool_call_id = "c1" });
    const loaded = try store.loadMessages(arena);
    store.close();
    try testing.expectEqual(@as(usize, 16384), loaded.items[0].content.len);
}

test "e2e: mock SSE server validates auth and tools, write + session replay" {
    var arena_state = testArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    const MockServer = struct {
        listener: *Io.net.Server,
        io: Io,
        saw_auth: bool = false,
        saw_tools: bool = false,
        saw_tool_result: bool = false,
        failed: bool = false,

        fn run(ctx: *@This()) void {
            const responses = [_][]const u8{
                "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_w\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"note.txt\\\",\\\"content\\\":\\\"from mini-pi\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\ndata: [DONE]\n\n",
                "data: {\"choices\":[{\"delta\":{\"content\":\"created note.txt!\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n",
            };
            for (responses, 0..) |sse_body, round| {
                const stream = ctx.listener.accept(ctx.io) catch {
                    ctx.failed = true;
                    return;
                };
                defer stream.close(ctx.io);
                var rbuf: [8192]u8 = undefined;
                var wbuf: [4096]u8 = undefined;
                var sr = stream.reader(ctx.io, &rbuf);
                var sw = stream.writer(ctx.io, &wbuf);
                var http_srv = std.http.Server.init(&sr.interface, &sw.interface);
                var req = http_srv.receiveHead() catch {
                    ctx.failed = true;
                    return;
                };
                var hit = req.iterateHeaders();
                while (hit.next()) |h| {
                    if (std.ascii.eqlIgnoreCase(h.name, "authorization") and
                        std.mem.eql(u8, h.value, "Bearer test-key"))
                        ctx.saw_auth = true;
                }
                var body_buf: [8192]u8 = undefined;
                const br = req.readerExpectContinue(&body_buf) catch {
                    ctx.failed = true;
                    return;
                };
                // 请求体必须带 tools 定义和 write 的 schema——
                // mock 必须校验请求体，防止「漏发 tools」时测试假绿。
                const body = br.allocRemaining(std.heap.page_allocator, .limited(65536)) catch {
                    ctx.failed = true;
                    return;
                };
                defer std.heap.page_allocator.free(body);
                if (std.mem.find(u8, body, "\"tools\"") != null and
                    std.mem.find(u8, body, "\"write\"") != null and
                    std.mem.find(u8, body, "\"parameters\"") != null)
                    ctx.saw_tools = true;
                if (round == 1 and std.mem.find(u8, body, "wrote note.txt") != null)
                    ctx.saw_tool_result = true;

                req.respond(sse_body, .{
                    .keep_alive = false,
                    .extra_headers = &.{.{ .name = "content-type", .value = "text/event-stream" }},
                }) catch {
                    ctx.failed = true;
                    return;
                };
            }
        }
    };
    var srv: MockServer = .{ .listener = &listener, .io = io };
    const srv_thread = try std.Thread.spawn(.{}, MockServer.run, .{&srv});
    defer srv_thread.join();

    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    const url = try arena.print("http://127.0.0.1:{d}/v1/chat/completions", .{port});
    var llm: OpenAiProvider = .{
        .client = &client,
        .url = url,
        .api_key = "test-key",
        .model = "mock-model",
    };
    var ws: WorkspaceTools = .{ .io = io, .root = tmp.dir };
    const tools = ws.asTools();

    var msgs: std.ArrayList(Message) = .empty;
    try msgs.append(arena, .{ .role = .user, .content = "create note.txt" });
    const res = try runAgentLoop(arena, llm.provider(), &tools, &msgs, .{}, null, null);

    try testing.expect(!srv.failed);
    try testing.expect(srv.saw_auth);
    try testing.expect(srv.saw_tools);
    try testing.expect(srv.saw_tool_result);
    try testing.expectEqual(@as(usize, 2), res.turns);
    try testing.expectEqualStrings("created note.txt!", res.final_text);
    const written = try tmp.dir.readFileAlloc(io, "note.txt", arena, .limited(1024));
    try testing.expectEqualStrings("from mini-pi", written);

    // 会话落盘回放：比内容不只比条数。
    var store = try SessionStore.open(arena, io, tmp.dir, "session.jsonl", .{});
    for (msgs.items) |m| try store.appendMessage(arena, m);
    const replayed = try store.loadMessages(arena);
    store.close();
    try testing.expectEqual(msgs.items.len, replayed.items.len);
    for (msgs.items, replayed.items) |a, b| {
        try testing.expectEqual(a.role, b.role);
        try testing.expectEqualStrings(a.content, b.content);
        try testing.expectEqual(a.tool_calls.len, b.tool_calls.len);
    }
}

test "sse: usage tail chunk parsed; missing usage stays null" {
    var arena_state = testArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // include_usage 的标准形态：普通块 usage=null，
    // 最后多一个 choices=[] 的 usage 块，然后 [DONE]。
    const sse =
        "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"},\"finish_reason\":\"stop\"}],\"usage\":null}\n\n" ++
        "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":1234,\"completion_tokens\":56,\"total_tokens\":1290}}\n\n" ++
        "data: [DONE]\n\n";
    var r = Io.Reader.fixed(sse);
    const turn = try parseSseStream(arena, &r, .{}, null, null);
    try testing.expectEqualStrings("hi", turn.content);
    try testing.expectEqual(@as(u64, 1234), turn.usage.?.prompt_tokens);
    try testing.expectEqual(@as(u64, 56), turn.usage.?.completion_tokens);

    // 端点不给 usage：null，不是 0，meter 才能显示未知。
    var r2 = Io.Reader.fixed("data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\ndata: [DONE]\n\n");
    const turn2 = try parseSseStream(arena, &r2, .{}, null, null);
    try testing.expect(turn2.usage == null);
}

test "buildRequestBody: stream_options include_usage sent" {
    var arena_state = testArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body = try buildRequestBody(arena, "m", &.{.{ .role = .user, .content = "hi" }}, &.{});
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, body, .{});
    const opts = parsed.value.object.get("stream_options").?.object;
    try testing.expect(opts.get("include_usage").?.bool);
}

test "meter: accumulation, format, unknown and partial usage, cost" {
    var arena_state = testArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var m: Meter = .{};
    m.recordTurn(.{ .prompt_tokens = 10_000, .completion_tokens = 1_000 }, 2);
    m.recordTurn(.{ .prompt_tokens = 2_300, .completion_tokens = 200 }, 3);
    m.recordTurn(null, 0); // 这轮上游没给 usage
    m.elapsed_ms = 8_400;
    try testing.expectEqual(@as(usize, 3), m.turns);
    try testing.expectEqual(@as(usize, 5), m.tool_calls);
    try testing.expectEqual(@as(u64, 12_300), m.prompt_tokens);
    const line = try m.format(arena);
    try testing.expectEqualStrings(
        "[meter] turns=3 tools=5 prompt=12.3k completion=1.2k elapsed=8.4s (partial usage)",
        line,
    );

    // 全无 usage：显示 ? 不显示 0；没配单价不显示费用。
    var m2: Meter = .{};
    m2.recordTurn(null, 1);
    const line2 = try m2.format(arena);
    try testing.expectEqualStrings(
        "[meter] turns=1 tools=1 prompt=? completion=? elapsed=0.0s",
        line2,
    );

    // 配了单价才显示估算费用：12.3k*2/M + 1.2k*8/M = 0.0342
    m.prompt_price_per_million = 2;
    m.completion_price_per_million = 8;
    try testing.expectApproxEqAbs(@as(f64, 0.0342), m.estimatedCost(), 1e-9);
    const line3 = try m.format(arena);
    try testing.expect(std.mem.find(u8, line3, "cost~0.0342") != null);
}

test "agent loop: meter events and LoopResult summary" {
    var arena_state = testArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Mock = struct {
        step: usize = 0,
        fn complete(ctx: *anyopaque, a: std.mem.Allocator, _: []const Message, _: []const Tool) !AssistantTurn {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            defer self.step += 1;
            if (self.step == 0) {
                const calls = try a.dupe(ToolCall, &.{.{
                    .id = "c1",
                    .name = "echo",
                    .arguments_json = "{}",
                }});
                return .{ .tool_calls = calls, .usage = .{ .prompt_tokens = 100, .completion_tokens = 10 } };
            }
            return .{ .content = "done", .usage = .{ .prompt_tokens = 150, .completion_tokens = 20 } };
        }
    };
    const Echo = struct {
        fn run(_: *anyopaque, _: std.mem.Allocator, _: []const u8) ![]const u8 {
            return "ok";
        }
    };
    const Recorder = struct {
        meter_events: usize = 0,
        last: Meter = .{},
        fn onEvent(ctx: ?*anyopaque, ev: Event) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (ev == .meter_update) {
                self.meter_events += 1;
                self.last = ev.meter_update;
            }
        }
    };
    var mock: Mock = .{};
    var rec: Recorder = .{};
    var dummy: u8 = 0;
    const tools = [_]Tool{.{
        .name = "echo",
        .description = "echo",
        .parameters_json = "{\"type\":\"object\"}",
        .ctx = &dummy,
        .execute_fn = Echo.run,
    }};
    var msgs: std.ArrayList(Message) = .empty;
    try msgs.append(arena, systemMessage(.minimal));
    try msgs.append(arena, .{ .role = .user, .content = "go" });
    const res = try runAgentLoop(
        arena,
        .{ .ctx = &mock, .complete_fn = Mock.complete },
        &tools,
        &msgs,
        .{ .io = testing.io },
        &rec,
        Recorder.onEvent,
    );
    // 每轮一条 meter 事件，快照是累加值不是单轮值。
    try testing.expectEqual(@as(usize, 2), rec.meter_events);
    try testing.expectEqual(@as(u64, 250), rec.last.prompt_tokens);
    try testing.expectEqual(@as(usize, 2), res.meter.turns);
    try testing.expectEqual(@as(usize, 1), res.meter.tool_calls);
    try testing.expectEqual(@as(u64, 250), res.meter.prompt_tokens);
    try testing.expectEqual(@as(u64, 30), res.meter.completion_tokens);
    try testing.expectEqual(@as(usize, 2), res.meter.usage_turns);
}

test "prompt modes: full vs minimal selection" {
    try testing.expectEqualStrings(full_system_prompt, systemPrompt(.full));
    try testing.expectEqualStrings(minimal_system_prompt, systemPrompt(.minimal));
    // 极简版必须真的极简（对照实验的前提），且工具与安全底线不能砍：
    // bash 确认和不读密钥两条，两种模式都得在。
    try testing.expect(minimal_system_prompt.len < full_system_prompt.len);
    try testing.expect(minimal_system_prompt.len < 400);
    for ([_][]const u8{ full_system_prompt, minimal_system_prompt }) |p| {
        try testing.expect(std.mem.find(u8, p, "bash") != null);
        try testing.expect(std.mem.find(u8, p, "secrets") != null);
    }
    const msg = systemMessage(.full);
    try testing.expectEqual(Role.system, msg.role);
    try testing.expectEqualStrings(full_system_prompt, msg.content);
}

test "cli: parse args, env defaults, NO_COLOR and errors" {
    const gpa = testing.allocator;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("OPENAI_BASE_URL", "https://api.example.com/v1/chat/completions");
    try env.put("OPENAI_API_KEY", "sk-test");
    try env.put("OPENAI_MODEL", "demo-model");

    const cfg = try parseCliArgs(&.{
        "--session",
        "chat.jsonl",
        "--prompt-mode=minimal",
        "--max-steps=8",
        "--prompt-price=1.5",
        "--no-color",
    }, &env);
    try testing.expectEqualStrings("https://api.example.com/v1/chat/completions", cfg.base_url);
    try testing.expectEqualStrings("sk-test", cfg.api_key);
    try testing.expectEqualStrings("demo-model", cfg.model);
    try testing.expectEqualStrings("chat.jsonl", cfg.session_path.?);
    try testing.expectEqual(PromptMode.minimal, cfg.prompt_mode);
    try testing.expectEqual(@as(usize, 8), cfg.loop_cfg.max_steps);
    try testing.expectApproxEqAbs(@as(f64, 1.5), cfg.loop_cfg.prompt_price_per_million, 1e-9);
    try testing.expect(cfg.no_color);

    try testing.expect(shouldUseColor(true, null));
    try testing.expect(shouldUseColor(true, ""));
    try testing.expect(!shouldUseColor(true, "1"));
    try testing.expect(!shouldUseColor(false, null));

    try testing.expectError(error.UnknownArg, parseCliArgs(&.{"--wat"}, &env));
    try testing.expectError(error.MissingValue, parseCliArgs(&.{"--session"}, &env));
    try testing.expectError(error.InvalidPromptMode, parseCliArgs(&.{"--prompt-mode=fast"}, &env));
    try testing.expectError(error.InvalidNumber, parseCliArgs(&.{"--max-steps=0"}, &env));
}

test "cli: PromptApprover accepts y/yes and denies default/empty/eof" {
    const cases = [_]struct { input: []const u8, expected: bool }{
        .{ .input = "y\n", .expected = true },
        .{ .input = "YES\r\n", .expected = true },
        .{ .input = "  yes  \n", .expected = true },
        .{ .input = "n\n", .expected = false },
        .{ .input = "\n", .expected = false },
        .{ .input = "", .expected = false },
    };
    for (cases) |c| {
        var in_r = Io.Reader.fixed(c.input);
        var out_aw: Io.Writer.Allocating = .init(testing.allocator);
        defer out_aw.deinit();
        var pa: PromptApprover = .{
            .in = &in_r,
            .out = &out_aw.writer,
            .use_color = false,
        };
        try testing.expectEqual(c.expected, pa.approver().approve("echo hi"));
        try testing.expect(std.mem.find(u8, out_aw.written(), "[bash?] echo hi") != null);
        try testing.expect(std.mem.find(u8, out_aw.written(), "[y/N]") != null);
    }
}

test "cli: TerminalRenderer plain vs ANSI color output" {
    const call: ToolCall = .{
        .id = "c1",
        .name = "read",
        .arguments_json = "{\"path\":\"a.zig\"}",
    };
    var meter: Meter = .{};
    meter.recordTurn(.{ .prompt_tokens = 120, .completion_tokens = 30 }, 1);
    meter.elapsed_ms = 500;

    // Plain mode: zero escape sequences
    {
        var aw: Io.Writer.Allocating = .init(testing.allocator);
        defer aw.deinit();
        var r: TerminalRenderer = .{ .out = &aw.writer, .use_color = false };
        r.render(.{ .tool_start = call });
        r.render(.{ .tool_done = .{ .id = "c1", .output = "hello", .is_error = false } });
        r.render(.{ .assistant_text = "done" });
        r.render(.{ .meter_update = meter });
        const out = aw.written();
        try testing.expect(std.mem.find(u8, out, "\x1b[") == null);
        try testing.expect(std.mem.find(u8, out, "[tool] read {\"path\":\"a.zig\"}") != null);
        try testing.expect(std.mem.find(u8, out, "-> ok (5B)") != null);
        try testing.expect(std.mem.find(u8, out, "done\n") != null);
        try testing.expect(std.mem.find(u8, out, "[meter] turns=1 tools=1") != null);
    }

    // Color mode: includes ANSI escapes
    {
        var aw: Io.Writer.Allocating = .init(testing.allocator);
        defer aw.deinit();
        var r: TerminalRenderer = .{ .out = &aw.writer, .use_color = true };
        r.render(.{ .tool_done = .{ .id = "c1", .output = "boom\nsecond", .is_error = true } });
        const out = aw.written();
        try testing.expect(std.mem.find(u8, out, ansi_red) != null);
        try testing.expect(std.mem.find(u8, out, "boom") != null);
        try testing.expect(std.mem.find(u8, out, "second") == null);
    }
}

test "cli: runRepl multi-turn, scratch arena reset, session persist and /quit" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var history_state: std.heap.ArenaAllocator = .init(gpa);
    defer history_state.deinit();
    const history_arena = history_state.allocator();

    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();

    var store = try SessionStore.open(history_arena, io, tmp.dir, "repl.jsonl", .{});
    defer store.close();

    const Mock = struct {
        step: usize = 0,
        fn complete(ctx: *anyopaque, a: std.mem.Allocator, msgs: []const Message, _: []const Tool) !AssistantTurn {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            defer self.step += 1;
            const last = msgs[msgs.len - 1];
            if (self.step == 0) {
                return .{
                    .content = try a.print("echo:{s}", .{last.content}),
                    .usage = .{ .prompt_tokens = 10, .completion_tokens = 5 },
                };
            }
            // 第 2 轮检查上一轮的 assistant 回复在 scratch reset 后仍然完好无损。
            try testing.expectEqualStrings("echo:first", msgs[2].content);
            return .{ .content = try a.dupe(u8, "second-ok") };
        }
    };
    var mock: Mock = .{};
    var messages: std.ArrayList(Message) = .empty;
    const sys = systemMessage(.minimal);
    try messages.append(history_arena, sys);
    try store.appendMessage(scratch_state.allocator(), sys);
    _ = scratch_state.reset(.retain_capacity);

    var in_r = Io.Reader.fixed("\nfirst\nsecond\n/quit\n");
    var out_aw: Io.Writer.Allocating = .init(gpa);
    defer out_aw.deinit();
    var renderer: TerminalRenderer = .{ .out = &out_aw.writer, .use_color = false };

    try runRepl(
        history_arena,
        &scratch_state,
        &in_r,
        &renderer,
        .{ .ctx = &mock, .complete_fn = Mock.complete },
        &.{},
        &messages,
        &store,
        .{ .io = io },
    );

    // system + 2 * (user + assistant) = 5 条
    try testing.expectEqual(@as(usize, 5), messages.items.len);
    try testing.expectEqualStrings("echo:first", messages.items[2].content);
    try testing.expectEqualStrings("second-ok", messages.items[4].content);

    var loaded = try store.loadMessages(history_arena);
    defer loaded.deinit(history_arena);
    try testing.expectEqual(@as(usize, 5), loaded.items.len);
    try testing.expectEqualStrings("second-ok", loaded.items[4].content);
}
