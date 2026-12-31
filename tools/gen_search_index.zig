//! Build-time search index generator for ZNotes.
//! Walks `content/**/*.smd`, extracts frontmatter, headings (with `$heading.id`),
//! cleaned prose text, and code blocks, and writes a compact JSON index.
//!
//! Usage:
//!   zig run tools/gen_search_index.zig -- [content_dir] [output_json]
//! Defaults:
//!   content_dir = content
//!   output_json = assets/search-index.json

const std = @import("std");
const Io = std.Io;
const path = Io.Dir.path;

const default_content_dir = "content";
const default_output_path = "assets/search-index.json";
const max_file_bytes = 2 * 1024 * 1024;

pub const Section = struct {
    t: []const u8,
    id: []const u8,
    p: []const u8,
    c: []const u8,
};

pub const Doc = struct {
    t: []const u8,
    u: []const u8,
    s: []const u8,
    d: []const u8,
    h: []const Section,
};

const Frontmatter = struct {
    title: []const u8 = "",
    description: []const u8 = "",
    layout: []const u8 = "",
    body: []const u8 = "",
};

const HeadingInfo = struct {
    text: []const u8,
    id: []const u8,
};

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn strLessThan(a: []const u8, b: []const u8) bool {
    const n = @min(a.len, b.len);
    for (0..n) |i| {
        if (a[i] != b[i]) return a[i] < b[i];
    }
    return a.len < b.len;
}

fn sortStrings(items: [][]const u8) void {
    var i: usize = 1;
    while (i < items.len) : (i += 1) {
        const key = items[i];
        var j: usize = i;
        while (j > 0 and strLessThan(key, items[j - 1])) : (j -= 1) {
            items[j] = items[j - 1];
        }
        items[j] = key;
    }
}

fn findMatchingParen(s: []const u8, open_idx: usize) ?usize {
    if (open_idx >= s.len or s[open_idx] != '(') return null;
    var depth: usize = 0;
    var i: usize = open_idx;
    while (i < s.len) : (i += 1) {
        if (s[i] == '(') {
            depth += 1;
        } else if (s[i] == ')') {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

fn extractFieldValue(line: []const u8, field: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, field)) return null;
    const after = std.mem.trimStart(u8, line[field.len..], " \t");
    if (!std.mem.startsWith(u8, after, "=")) return null;
    return after[1..];
}

fn normalizeSlashes(gpa: std.mem.Allocator, raw: []const u8) ![]u8 {
    const out = try gpa.dupe(u8, raw);
    if (path.sep != '/') {
        for (out) |*ch| {
            if (ch.* == path.sep) ch.* = '/';
        }
    }
    return out;
}

fn relPathToUrl(gpa: std.mem.Allocator, rel: []const u8) ![]const u8 {
    if (std.mem.eql(u8, rel, "index.smd")) return "";
    if (std.mem.endsWith(u8, rel, "/index.smd")) {
        const prefix = rel[0 .. rel.len - "index.smd".len];
        return try gpa.dupe(u8, prefix);
    }
    if (std.mem.endsWith(u8, rel, ".smd")) {
        const stem = rel[0 .. rel.len - ".smd".len];
        return try std.mem.concat(gpa, u8, &.{ stem, "/" });
    }
    return try gpa.dupe(u8, rel);
}

fn sectionKeyFromRel(rel: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, rel, "index.smd")) return null;
    const slash = std.mem.findScalar(u8, rel, '/') orelse return null;
    return rel[0..slash];
}

fn parseZiggyString(gpa: std.mem.Allocator, raw: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r,");
    if (trimmed.len < 2 or trimmed[0] != '"') return "";

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    var i: usize = 1;
    while (i < trimmed.len) : (i += 1) {
        const ch = trimmed[i];
        if (ch == '"') break;
        if (ch == '\\' and i + 1 < trimmed.len) {
            i += 1;
            switch (trimmed[i]) {
                'n' => try out.append(gpa, '\n'),
                'r' => try out.append(gpa, '\r'),
                't' => try out.append(gpa, '\t'),
                '"' => try out.append(gpa, '"'),
                '\\' => try out.append(gpa, '\\'),
                else => |esc| try out.append(gpa, esc),
            }
        } else {
            try out.append(gpa, ch);
        }
    }
    return try out.toOwnedSlice(gpa);
}

fn parseFrontmatter(gpa: std.mem.Allocator, raw_input: []const u8) !Frontmatter {
    var input = raw_input;
    if (std.mem.startsWith(u8, input, "\xef\xbb\xbf")) {
        input = input[3..];
    }

    var fm: Frontmatter = .{ .body = input };
    if (!std.mem.startsWith(u8, input, "---\n") and !std.mem.startsWith(u8, input, "---\r\n")) {
        return fm;
    }

    const after_open = if (std.mem.startsWith(u8, input, "---\r\n")) input[5..] else input[4..];
    var pos: usize = 0;
    var fm_end: ?usize = null;
    var body_start: usize = after_open.len;

    while (pos < after_open.len) {
        const nl = std.mem.findScalarPos(u8, after_open, pos, '\n') orelse after_open.len;
        const line = std.mem.trimEnd(u8, after_open[pos..nl], "\r");
        if (std.mem.eql(u8, line, "---")) {
            fm_end = pos;
            body_start = if (nl < after_open.len) nl + 1 else after_open.len;
            break;
        }
        pos = if (nl < after_open.len) nl + 1 else after_open.len;
    }

    const end_idx = fm_end orelse return fm;
    const header = after_open[0..end_idx];
    fm.body = after_open[body_start..];

    var line_start: usize = 0;
    while (line_start < header.len) {
        const nl = std.mem.findScalarPos(u8, header, line_start, '\n') orelse header.len;
        const line = std.mem.trim(u8, header[line_start..nl], " \t\r");
        line_start = if (nl < header.len) nl + 1 else header.len;

        if (extractFieldValue(line, ".title")) |val| {
            fm.title = try parseZiggyString(gpa, val);
        } else if (extractFieldValue(line, ".description")) |val| {
            fm.description = try parseZiggyString(gpa, val);
        } else if (extractFieldValue(line, ".layout")) |val| {
            fm.layout = try parseZiggyString(gpa, val);
        }
    }
    return fm;
}

fn appendCollapsed(gpa: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    for (text) |ch| {
        if (isSpace(ch)) {
            if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') {
                try out.append(gpa, ' ');
            }
        } else {
            try out.append(gpa, ch);
        }
    }
}

fn appendInlineClean(gpa: std.mem.Allocator, out: *std.ArrayList(u8), raw: []const u8) !void {
    var i: usize = 0;
    while (i < raw.len) {
        // Markdown / SuperMD image: ![alt](...) -> alt
        if (raw[i] == '!' and i + 1 < raw.len and raw[i + 1] == '[') {
            if (std.mem.findScalarPos(u8, raw, i + 2, ']')) |close_br| {
                if (close_br + 1 < raw.len and raw[close_br + 1] == '(') {
                    if (findMatchingParen(raw, close_br + 1)) |close_paren| {
                        try appendInlineClean(gpa, out, raw[i + 2 .. close_br]);
                        i = close_paren + 1;
                        continue;
                    }
                }
            }
        }
        // Markdown / SuperMD link: [label](url or $directive) -> label
        if (raw[i] == '[') {
            if (std.mem.findScalarPos(u8, raw, i + 1, ']')) |close_br| {
                if (close_br + 1 < raw.len and raw[close_br + 1] == '(') {
                    if (findMatchingParen(raw, close_br + 1)) |close_paren| {
                        try appendInlineClean(gpa, out, raw[i + 1 .. close_br]);
                        i = close_paren + 1;
                        continue;
                    }
                }
            }
        }
        // Inline code: keep content, drop backticks
        if (raw[i] == '`') {
            i += 1;
            continue;
        }
        // Emphasis markers: drop ** and __ (keep single _ inside identifiers like foo_bar)
        if (raw[i] == '*' and i + 1 < raw.len and raw[i + 1] == '*') {
            i += 2;
            continue;
        }
        if (raw[i] == '*') {
            i += 1;
            continue;
        }
        if (raw[i] == '_' and i + 1 < raw.len and raw[i + 1] == '_') {
            i += 2;
            continue;
        }
        if (raw[i] == '|') {
            if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') {
                try out.append(gpa, ' ');
            }
            i += 1;
            continue;
        }
        if (isSpace(raw[i])) {
            if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') {
                try out.append(gpa, ' ');
            }
        } else {
            try out.append(gpa, raw[i]);
        }
        i += 1;
    }
}

fn cleanInline(gpa: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try appendInlineClean(gpa, &out, raw);
    const trimmed = std.mem.trim(u8, out.items, " ");
    return try gpa.dupe(u8, trimmed);
}

fn parseHeadingLine(gpa: std.mem.Allocator, line: []const u8) !?HeadingInfo {
    var level: usize = 0;
    while (level < line.len and line[level] == '#') : (level += 1) {}
    if (level == 0 or level > 4) return null;
    if (level >= line.len or (line[level] != ' ' and line[level] != '\t')) return null;

    const rest = std.mem.trim(u8, line[level..], " \t\r");
    if (rest.len == 0) return null;

    // SuperMD form: [Heading text]($heading.id("anchor-id"))
    if (rest[0] == '[') {
        const marker = "]($heading.id(";
        if (std.mem.find(u8, rest, marker)) |m_idx| {
            const label_raw = rest[1..m_idx];
            const id_start = m_idx + marker.len;
            const tail = rest[id_start..];
            if (std.mem.findScalar(u8, tail, ')')) |close_idx| {
                const quoted = std.mem.trim(u8, tail[0..close_idx], " \t\"'");
                const text = try cleanInline(gpa, label_raw);
                return .{
                    .text = text,
                    .id = try gpa.dupe(u8, quoted),
                };
            }
        }
    }

    return .{
        .text = try cleanInline(gpa, rest),
        .id = "",
    };
}

fn stripLinePrefix(raw_line: []const u8) []const u8 {
    var s = std.mem.trim(u8, raw_line, " \t\r");
    while (std.mem.startsWith(u8, s, ">")) {
        s = std.mem.trimStart(u8, s[1..], " \t");
    }
    if (std.mem.startsWith(u8, s, "- ") or std.mem.startsWith(u8, s, "* ") or std.mem.startsWith(u8, s, "+ ")) {
        s = std.mem.trimStart(u8, s[2..], " \t");
    } else {
        var idx: usize = 0;
        while (idx < s.len and isDigit(s[idx])) : (idx += 1) {}
        if (idx > 0 and idx + 1 < s.len and s[idx] == '.' and s[idx + 1] == ' ') {
            s = std.mem.trimStart(u8, s[idx + 2 ..], " \t");
        }
    }
    return s;
}

fn isDividerLine(s: []const u8) bool {
    if (s.len < 3) return false;
    var has_bar = false;
    var has_dash = false;
    for (s) |ch| {
        if (ch == '|') {
            has_bar = true;
        } else if (ch == '-') {
            has_dash = true;
        } else if (ch != ':' and ch != ' ' and ch != '\t' and ch != '*') {
            return false;
        }
    }
    return has_dash or (!has_bar and s.len >= 3);
}

fn countFenceBackticks(trimmed: []const u8) usize {
    var n: usize = 0;
    while (n < trimmed.len and trimmed[n] == '`') : (n += 1) {}
    return if (n >= 3) n else 0;
}

fn parseSections(gpa: std.mem.Allocator, body: []const u8) ![]const Section {
    var sections: std.ArrayList(Section) = .empty;
    errdefer sections.deinit(gpa);

    var cur_title: []const u8 = "";
    var cur_id: []const u8 = "";
    var prose: std.ArrayList(u8) = .empty;
    defer prose.deinit(gpa);
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(gpa);

    var fence_len: usize = 0;
    var pos: usize = 0;

    while (pos < body.len) {
        const nl = std.mem.findScalarPos(u8, body, pos, '\n') orelse body.len;
        const raw_line = std.mem.trimEnd(u8, body[pos..nl], "\r");
        pos = if (nl < body.len) nl + 1 else body.len;

        const trimmed = std.mem.trimStart(u8, raw_line, " \t");
        const bt = countFenceBackticks(trimmed);
        if (fence_len == 0) {
            if (bt >= 3) {
                fence_len = bt;
                continue;
            }
        } else {
            const after_bt = std.mem.trim(u8, trimmed[bt..], " \t");
            if (bt >= fence_len and after_bt.len == 0) {
                fence_len = 0;
                continue;
            }
            if (trimmed.len > 0) {
                if (code.items.len > 0 and code.items[code.items.len - 1] != ' ') {
                    try code.append(gpa, ' ');
                }
                try appendCollapsed(gpa, &code, trimmed);
            }
            continue;
        }

        if (try parseHeadingLine(gpa, trimmed)) |heading| {
            const p_trimmed = std.mem.trim(u8, prose.items, " ");
            const c_trimmed = std.mem.trim(u8, code.items, " ");
            if (cur_title.len > 0 or p_trimmed.len > 0 or c_trimmed.len > 0) {
                try sections.append(gpa, .{
                    .t = cur_title,
                    .id = cur_id,
                    .p = try gpa.dupe(u8, p_trimmed),
                    .c = try gpa.dupe(u8, c_trimmed),
                });
            }
            prose.clearRetainingCapacity();
            code.clearRetainingCapacity();
            cur_title = heading.text;
            cur_id = heading.id;
            continue;
        }

        const line = stripLinePrefix(raw_line);
        if (line.len == 0 or isDividerLine(line)) continue;

        if (prose.items.len > 0 and prose.items[prose.items.len - 1] != ' ') {
            try prose.append(gpa, ' ');
        }
        try appendInlineClean(gpa, &prose, line);
    }

    const p_trimmed = std.mem.trim(u8, prose.items, " ");
    const c_trimmed = std.mem.trim(u8, code.items, " ");
    if (cur_title.len > 0 or p_trimmed.len > 0 or c_trimmed.len > 0) {
        try sections.append(gpa, .{
            .t = cur_title,
            .id = cur_id,
            .p = try gpa.dupe(u8, p_trimmed),
            .c = try gpa.dupe(u8, c_trimmed),
        });
    }

    return try sections.toOwnedSlice(gpa);
}

fn buildIndexJson(gpa: std.mem.Allocator, io: Io, root_dir: Io.Dir, content_dir_path: []const u8) ![]u8 {
    var content_dir = try root_dir.openDir(io, content_dir_path, .{ .iterate = true });
    defer content_dir.close(io);

    var walker = try content_dir.walk(gpa);
    defer walker.deinit();

    var rel_paths: std.ArrayList([]const u8) = .empty;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.path, ".smd")) continue;
        try rel_paths.append(gpa, try normalizeSlashes(gpa, entry.path));
    }
    sortStrings(rel_paths.items);

    var section_titles: std.StringHashMap([]const u8) = .init(gpa);
    defer section_titles.deinit();

    const ParsedFile = struct {
        rel: []const u8,
        fm: Frontmatter,
    };
    var parsed_files: std.ArrayList(ParsedFile) = .empty;

    for (rel_paths.items) |rel| {
        const raw = try content_dir.readFileAlloc(io, rel, gpa, .limited(max_file_bytes));
        const fm = try parseFrontmatter(gpa, raw);
        try parsed_files.append(gpa, .{ .rel = rel, .fm = fm });

        if (std.mem.endsWith(u8, rel, "/index.smd")) {
            const dir_key = rel[0 .. rel.len - "/index.smd".len];
            if (fm.title.len > 0) {
                try section_titles.put(dir_key, fm.title);
            }
        }
    }

    var docs: std.ArrayList(Doc) = .empty;
    for (parsed_files.items) |pf| {
        const url = try relPathToUrl(gpa, pf.rel);
        const sec_name = if (sectionKeyFromRel(pf.rel)) |key|
            (section_titles.get(key) orelse key)
        else
            "";
        const sections = try parseSections(gpa, pf.fm.body);

        try docs.append(gpa, .{
            .t = pf.fm.title,
            .u = url,
            .s = sec_name,
            .d = pf.fm.description,
            .h = sections,
        });
    }

    var aw: Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    try std.json.Stringify.value(docs.items, .{}, &aw.writer);
    try aw.writer.writeByte('\n');
    return try aw.toOwnedSlice();
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    const content_dir = if (args.len >= 2) args[1] else default_content_dir;
    const output_path = if (args.len >= 3) args[2] else default_output_path;

    const cwd = Io.Dir.cwd();
    const json_bytes = try buildIndexJson(arena, io, cwd, content_dir);

    var af = try cwd.createFileAtomic(io, output_path, .{
        .replace = true,
        .make_path = true,
    });
    defer af.deinit(io);
    try af.file.writeStreamingAll(io, json_bytes);
    try af.replace(io);

    var buf: [256]u8 = undefined;
    var fw = Io.File.stdout().writerStreaming(io, &buf);
    try fw.interface.print("Generated {s} ({d} bytes)\n", .{ output_path, json_bytes.len });
    try fw.interface.flush();
}

test "relPathToUrl handles root, sections, and articles" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();

    try std.testing.expectEqualStrings("", try relPathToUrl(gpa, "index.smd"));
    try std.testing.expectEqualStrings("syntax/", try relPathToUrl(gpa, "syntax.smd"));
    try std.testing.expectEqualStrings("stdlib/", try relPathToUrl(gpa, "stdlib/index.smd"));
    try std.testing.expectEqualStrings("stdlib/io/", try relPathToUrl(gpa, "stdlib/io.smd"));
}

test "parseFrontmatter extracts title, description, and layout" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();

    const raw =
        \\---
        \\.title = "测试 \"标题\"",
        \\.description = "一句话简介。",
        \\.date = .date("2026-12-24T19:40:00"),
        \\.layout = "doc.shtml",
        \\---
        \\
        \\正文内容
    ;
    const fm = try parseFrontmatter(gpa, raw);
    try std.testing.expectEqualStrings("测试 \"标题\"", fm.title);
    try std.testing.expectEqualStrings("一句话简介。", fm.description);
    try std.testing.expectEqualStrings("doc.shtml", fm.layout);
    try std.testing.expect(std.mem.find(u8, fm.body, "正文内容") != null);
}

test "parseHeadingLine handles SuperMD anchors and plain headings" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();

    const h1 = (try parseHeadingLine(gpa, "# [1. CLI 与最小 `build.zig`]($heading.id(\"s1\"))")).?;
    try std.testing.expectEqualStrings("1. CLI 与最小 build.zig", h1.text);
    try std.testing.expectEqualStrings("s1", h1.id);

    const h2 = (try parseHeadingLine(gpa, "## 路径沙箱")).?;
    try std.testing.expectEqualStrings("路径沙箱", h2.text);
    try std.testing.expectEqualStrings("", h2.id);

    try std.testing.expect((try parseHeadingLine(gpa, "普通正文")) == null);
}

test "parseSections separates prose from fenced code and ignores shell comments" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();

    const body =
        \\前言，参考 [IO 笔记](/stdlib/io/) 与 `std.Io`。
        \\
        \\# [1. 示例]($heading.id("demo"))
        \\
        \\- 使用 **ArenaAllocator** 管理生命周期。
        \\
        \\```sh
        \\# 这是 shell 注释，不是标题
        \\zig build test
        \\```
        \\
        \\结尾说明。
    ;
    const sections = try parseSections(gpa, body);
    try std.testing.expectEqual(@as(usize, 2), sections.len);
    try std.testing.expectEqualStrings("", sections[0].id);
    try std.testing.expect(std.mem.find(u8, sections[0].p, "IO 笔记") != null);
    try std.testing.expect(std.mem.find(u8, sections[0].p, "std.Io") != null);
    try std.testing.expect(std.mem.find(u8, sections[0].p, "/stdlib/io/") == null);

    try std.testing.expectEqualStrings("demo", sections[1].id);
    try std.testing.expectEqualStrings("1. 示例", sections[1].t);
    try std.testing.expect(std.mem.find(u8, sections[1].p, "ArenaAllocator") != null);
    try std.testing.expect(std.mem.find(u8, sections[1].p, "结尾说明") != null);
    try std.testing.expect(std.mem.find(u8, sections[1].c, "zig build test") != null);
    try std.testing.expect(std.mem.find(u8, sections[1].p, "shell 注释") == null);
}

test "buildIndexJson walks temp directory and outputs valid JSON" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const index_smd =
        \\---
        \\.title = "标准库实战",
        \\.description = "标准库目录",
        \\.layout = "section.shtml",
        \\---
    ;
    const io_smd =
        \\---
        \\.title = "std.Io 笔记",
        \\.description = "文件与流",
        \\.layout = "doc.shtml",
        \\---
        \\
        \\# [读写]($heading.id("rw"))
        \\
        \\使用 `readFileAlloc`，参见 [配置](/stdlib/fs-config/)。
        \\
        \\```zig
        \\const x = 1;
        \\```
    ;

    try tmp.dir.createDirPath(io, "content/stdlib");
    try tmp.dir.writeFile(io, .{ .sub_path = "content/stdlib/index.smd", .data = index_smd });
    try tmp.dir.writeFile(io, .{ .sub_path = "content/stdlib/io.smd", .data = io_smd });

    const json = try buildIndexJson(gpa, io, tmp.dir, "content");
    const parsed = try std.json.parseFromSlice([]const Doc, gpa, json, .{});
    defer parsed.deinit();

    try std.testing.expectEqual(@as(usize, 2), parsed.value.len);
    try std.testing.expectEqualStrings("stdlib/", parsed.value[0].u);
    try std.testing.expectEqualStrings("stdlib/io/", parsed.value[1].u);
    try std.testing.expectEqualStrings("标准库实战", parsed.value[1].s);
    try std.testing.expectEqual(@as(usize, 1), parsed.value[1].h.len);
    try std.testing.expectEqualStrings("rw", parsed.value[1].h[0].id);
    try std.testing.expect(std.mem.find(u8, parsed.value[1].h[0].c, "const x = 1;") != null);
}
