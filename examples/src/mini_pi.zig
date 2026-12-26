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

pub const AssistantTurn = struct {
    content: []const u8 = "",
    tool_calls: []const ToolCall = &.{},
    /// 上游 finish_reason（"stop"/"tool_calls"/"length"/"content_filter"...）。
    /// length/content_filter 表示输出被截断，loop 会拒绝执行其中的工具调用。
    finish_reason: ?[]const u8 = null,
};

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
    /// tools 必须传给 provider：真实请求要把工具定义发给模型，
    /// 这是旧版接口最大的缺口（complete(messages) 不带 tools）。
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
};

pub const LoopConfig = struct {
    max_steps: usize = 16,
    /// 单轮 tool_call 数量上限：max_steps 只限轮数，模型一轮返回一万个
    /// 调用照样能把费用和副作用打爆，所以单轮也要封顶。
    max_tool_calls_per_turn: usize = 16,
    /// 单个工具输出进历史的上限（字节），超出截断并标注。
    /// 工具输出每轮全量重发，不封顶上下文和费用是 O(n²) 膨胀。
    max_tool_output_bytes: usize = 32 * 1024,
};

pub const LoopResult = struct {
    turns: usize,
    final_text: []const u8,
    /// true 时 final_text 只是最后一轮的中间文本，不是模型给出的最终答复。
    hit_limit: bool,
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

    for (0..cfg.max_steps) |step| {
        const turn = try provider.complete(arena, messages.items, tools);
        try validateTurn(turn, cfg);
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
            return .{ .turns = step + 1, .final_text = last_text, .hit_limit = false };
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
    return .{ .turns = cfg.max_steps, .final_text = last_text, .hit_limit = true };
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
    /// 上游错误块 {"error": {...}}：choices 为空但这不是成功，
    /// 旧版会静默吞掉返回空 turn，必须报错。
    @"error": ?std.json.Value = null,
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
    delta_ctx: ?*anyopaque,
    on_text_delta: ?*const fn (ctx: ?*anyopaque, text: []const u8) void,

    fn handlePayload(self: *SseParser, payload: []const u8) !void {
        // 每块 JSON 用独立 arena 解析，解析完即释放，避免长流累积。
        // 注意 chunk_arena 挂在 gpa 上而不是 self.arena 上：
        // 挂在 arena 上 deinit 基本不回收，中间块会累积到整轮结束。
        var chunk_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer chunk_arena.deinit();

        const parsed = std.json.parseFromSlice(SseChunk, chunk_arena.allocator(), payload, .{
            .ignore_unknown_fields = true,
        }) catch return error.InvalidSseChunk;

        if (parsed.value.@"error" != null) return error.UpstreamError;
        if (parsed.value.choices.len == 0) return; // usage 等尾随块，忽略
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
            // 没有空行分隔的端点（每行一个事件）也要能工作：
            // [DONE] 立即结束；完整 JSON 在下一行到来前先不派发，
            // 靠空行或 EOF 派发，避免把多行 data 拆碎。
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
    /// 401/429/500；旧版把它们全压成同一个无信息错误）。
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
        // 旧版从 first+len 后找会误判唯一然后乱改。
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
                // 旧版 mock 不看请求体，所以「不带 tools」一直假绿。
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
