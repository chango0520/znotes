//! 对应文章: content/reading/zine.smd
//! 提炼并适配自 kristoff-it/zine v0.14.1 的三个地道 Zig 工程模式:
//!   1. Table(E, Size) / StringTable 驻留表 + enum(u32) 强类型句柄 + Adapted 查找
//!   2. PathName packed struct (两个 u32 拼成 64 位整数键) + 零分配 {f} Formatter
//!   3. Job tagged union 分发 + 单任务 Arena reset(.retain_capacity) 复用
//! 注: 原仓库当时依赖 Zig 0.16 API, 这里已按当前 Zig 0.17.1 适配并补全单测。
//! 验证: zig test examples/src/zine_patterns.zig

const std = @import("std");
const mem = std.mem;
const assert = std.debug.assert;
const Allocator = mem.Allocator;
const Io = std.Io;
const testing = std.testing;

// ---------------------------------------------------------------------------
// 模式 1: 字符串/组件驻留表 (改编自 Zine src/table.zig & src/StringTable.zig)
// ---------------------------------------------------------------------------

/// 通用驻留表: 把 []const E 紧凑存进同一块连续 ArrayList, 以 0 作结尾哨兵,
/// 对外只暴露 Size 大小的非穷尽枚举句柄 Element, 容器扩容搬家永不悬垂。
/// 前置条件: 元素序列内部不能包含 0。
pub fn Table(comptime E: type, comptime Size: type) type {
    if (@typeInfo(E) != .int) @compileError("E must be an integer type (e.g. u8 or u32)");
    switch (Size) {
        u16, u32, u64, usize => {},
        else => @compileError("Size must be u16, u32, u64, or usize"),
    }

    return struct {
        elements: std.ArrayList(E) = .empty,
        element_map: Element.Map = .empty,

        const Self = @This();
        pub const empty: Self = .{};

        /// 初始化并把偏移 0 保留给空序列（类似 Zine 要求 "" / &.{} 占据句柄 0），
        /// 这样所有非空 String 句柄都 >= 1，作为 PathTable 元素时绝不会撞上 0 哨兵。
        pub fn init(gpa: Allocator) !Self {
            var self: Self = .empty;
            errdefer self.deinit(gpa);
            const zero = try self.intern(gpa, &.{});
            assert(@backingInt(zero) == 0);
            return self;
        }

        pub fn deinit(self: *Self, gpa: Allocator) void {
            self.elements.deinit(gpa);
            self.element_map.deinit(gpa);
        }

        pub fn get(self: *const Self, key: []const E) ?Element {
            return self.element_map.getKeyAdapted(
                key,
                Element.MapIndexAdapter{ .elements = self.elements.items },
            );
        }

        /// 驻留一段序列并返回稳定句柄; 相同内容总是返回同一个句柄。
        /// 关键顺序: 先 ensureUnusedCapacity 再 getOrPutContextAdapted,
        /// 防止 map 插入新槽位后 elements 扩容 OOM 留下半成品脏键。
        pub fn intern(self: *Self, gpa: Allocator, key: []const E) !Element {
            assert(mem.findScalar(E, key, 0) == null);
            try self.elements.ensureUnusedCapacity(gpa, key.len + 1);

            const gop = try self.element_map.getOrPutContextAdapted(
                gpa,
                key,
                Element.MapIndexAdapter{ .elements = self.elements.items },
                Element.MapContext{ .elements = self.elements.items },
            );
            if (gop.found_existing) return gop.key_ptr.*;

            const off: Element = @fromBackingInt(@intCast(self.elements.items.len));
            self.elements.appendSliceAssumeCapacity(key);
            self.elements.appendAssumeCapacity(0);
            gop.key_ptr.* = off;
            return off;
        }

        pub fn slice(self: *const Self, handle: Element) [:0]const E {
            const tail = self.elements.items[@backingInt(handle)..];
            const end = mem.findScalar(E, tail, 0).?;
            return tail[0..end :0];
        }

        /// 非穷尽枚举句柄: 比裸 u32 多一层类型防火墙, 不能和其它表的索引混传
        pub const Element = enum(Size) {
            _,

            const Map = std.HashMapUnmanaged(
                Element,
                void,
                MapContext,
                std.hash_map.default_max_load_percentage,
            );

            const MapContext = struct {
                elements: []const E,

                pub fn eql(_: @This(), a: Element, b: Element) bool {
                    // 已驻留的相同内容必然拥有相同偏移量, O(1) 整数比较
                    return a == b;
                }

                pub fn hash(ctx: @This(), key: Element) u64 {
                    const tail = ctx.elements[@backingInt(key)..];
                    const s = tail[0..mem.findScalar(E, tail, 0).?];
                    return std.hash.Wyhash.hash(0, mem.sliceAsBytes(s));
                }
            };

            const MapIndexAdapter = struct {
                elements: []const E,

                pub fn eql(ctx: @This(), a: []const E, b: Element) bool {
                    const tail = ctx.elements[@backingInt(b)..];
                    const s = tail[0..mem.findScalar(E, tail, 0).?];
                    return mem.eql(E, a, s);
                }

                pub fn hash(_: @This(), a: []const E) u64 {
                    return std.hash.Wyhash.hash(0, mem.sliceAsBytes(a));
                }
            };
        };
    };
}

pub const StringTable = Table(u8, u32);
pub const String = StringTable.Element;

// PathTable 存的是 "目录段句柄数组", 复用同一个泛型 Table
pub const PathTable = Table(u32, u32);
pub const Path = PathTable.Element;

// ---------------------------------------------------------------------------
// 模式 2: packed struct 组合句柄 + 零分配 {f} Formatter (改编自 Zine PathTable.zig)
// ---------------------------------------------------------------------------

/// 把目录句柄和文件名句柄打包成 8 字节值, 可直接当 AutoHashMap key。
pub const PathName = packed struct {
    path: Path,
    name: String,

    pub fn fmt(
        self: PathName,
        st: *const StringTable,
        pt: *const PathTable,
    ) Formatter {
        return .{ .pn = self, .st = st, .pt = pt };
    }

    pub const Formatter = struct {
        pn: PathName,
        st: *const StringTable,
        pt: *const PathTable,

        pub fn format(f: Formatter, w: *Io.Writer) Io.Writer.Error!void {
            for (f.pt.slice(f.pn.path)) |seg_id| {
                const seg: String = @fromBackingInt(@intCast(seg_id));
                try w.writeAll(f.st.slice(seg));
                try w.writeAll("/");
            }
            try w.writeAll(f.st.slice(f.pn.name));
        }
    };
};

comptime {
    std.debug.assert(@sizeOf(PathName) == 8);
}

// ---------------------------------------------------------------------------
// 模式 3: tagged union 任务分发 + Arena reset(.retain_capacity) (改编自 Zine worker.zig)
// ---------------------------------------------------------------------------

pub const Job = union(enum) {
    intern_path: struct { dir: []const u8, file: []const u8 },
    count_bytes: struct { path: PathName },
    leave,
};

pub const Runner = struct {
    st: StringTable,
    pt: PathTable,
    sizes: std.AutoHashMapUnmanaged(PathName, usize) = .empty,
    scratch: std.heap.ArenaAllocator,

    pub fn init(gpa: Allocator) !Runner {
        var st = try StringTable.init(gpa);
        errdefer st.deinit(gpa);
        var pt = try PathTable.init(gpa);
        errdefer pt.deinit(gpa);
        return .{ .st = st, .pt = pt, .scratch = .init(gpa) };
    }

    pub fn deinit(self: *Runner, gpa: Allocator) void {
        self.sizes.deinit(gpa);
        self.pt.deinit(gpa);
        self.st.deinit(gpa);
        self.scratch.deinit();
    }

    /// 返回 false 表示收到 .leave 信号; 每执行完一个任务就复位临时 arena 但保留容量
    pub fn runOne(self: *Runner, gpa: Allocator, job: Job) !bool {
        defer _ = self.scratch.reset(.retain_capacity);
        const arena = self.scratch.allocator();

        switch (job) {
            .intern_path => |p| {
                var ids: std.ArrayList(u32) = .empty;
                var it = mem.tokenizeScalar(u8, p.dir, '/');
                while (it.next()) |seg| {
                    const id = try self.st.intern(gpa, seg);
                    try ids.append(arena, @backingInt(id));
                }
                const path_id = try self.pt.intern(gpa, ids.items);
                const name_id = try self.st.intern(gpa, p.file);
                try self.sizes.put(gpa, .{ .path = path_id, .name = name_id }, 0);
                return true;
            },
            .count_bytes => |p| {
                // 用临时 arena 格式化路径长度, 任务结束后自动回收
                const rendered = try arena.print("{f}", .{p.path.fmt(&self.st, &self.pt)});
                if (self.sizes.getPtr(p.path)) |slot| slot.* = rendered.len;
                return true;
            },
            .leave => return false,
        }
    }
};

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

test "StringTable interns and deduplicates with stable handles" {
    const gpa = testing.allocator;
    var st = try StringTable.init(gpa);
    defer st.deinit(gpa);

    const a1 = try st.intern(gpa, "stdlib");
    const b = try st.intern(gpa, "projects");
    const a2 = try st.intern(gpa, "stdlib");

    try testing.expectEqual(a1, a2);
    try testing.expect(a1 != b);
    try testing.expectEqual(a1, st.get("stdlib").?);
    try testing.expectEqual(@as(?String, null), st.get("missing"));
    try testing.expectEqualStrings("", st.slice(@fromBackingInt(@intCast(0))));
    try testing.expect(@backingInt(a1) > 0);
    try testing.expectEqualStrings("stdlib", st.slice(a1));
    try testing.expectEqualStrings("projects", st.slice(b));
}

test "PathName is an 8-byte packed key with zero-alloc formatting" {
    const gpa = testing.allocator;
    var st = try StringTable.init(gpa);
    defer st.deinit(gpa);
    var pt = try PathTable.init(gpa);
    defer pt.deinit(gpa);

    const s_content = try st.intern(gpa, "content");
    const s_reading = try st.intern(gpa, "reading");
    const s_file = try st.intern(gpa, "zine.smd");

    const p_dir = try pt.intern(gpa, &.{ @backingInt(s_content), @backingInt(s_reading) });
    const pn: PathName = .{ .path = p_dir, .name = s_file };

    var map: std.AutoHashMapUnmanaged(PathName, u32) = .empty;
    defer map.deinit(gpa);
    try map.put(gpa, pn, 42);
    try testing.expectEqual(@as(?u32, 42), map.get(pn));

    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try aw.writer.print("{f}", .{pn.fmt(&st, &pt)});
    try testing.expectEqualStrings("content/reading/zine.smd", aw.written());
}

test "Runner dispatches tagged-union jobs and reuses arena" {
    const gpa = testing.allocator;
    var runner = try Runner.init(gpa);
    defer runner.deinit(gpa);

    try testing.expect(try runner.runOne(gpa, .{
        .intern_path = .{ .dir = "content/reading", .file = "zine.smd" },
    }));

    var it = runner.sizes.keyIterator();
    const pn = it.next().?;
    try testing.expect(try runner.runOne(gpa, .{ .count_bytes = .{ .path = pn.* } }));
    try testing.expectEqual(@as(?usize, "content/reading/zine.smd".len), runner.sizes.get(pn.*));
    try testing.expect(!try runner.runOne(gpa, .leave));
}
