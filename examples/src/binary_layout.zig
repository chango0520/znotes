//! 对应文章: content/advanced/binary-layout.smd
//! 覆盖: extern struct 对齐与填充、packed struct 位域、字节序安全读写、
//!       零拷贝二进制帧(magic + flags + type + len + payload + crc32)编解码。
//! 验证: zig test examples/src/binary_layout.zig

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const testing = std.testing;

// ---------------------------------------------------------------------------
// 1. 内存布局: extern struct 字段重排消除 padding
// ---------------------------------------------------------------------------

/// 反例: 小字段夹在大字段之间, 编译器会插入大量对齐填充
pub const BadLayout = extern struct {
    tag: u8, // offset 0, 1B (+ 7B padding)
    id: u64, // offset 8, 8B
    kind: u16, // offset 16, 2B (+ 2B padding)
    count: u32, // offset 20, 4B -> 总计 24B
};

/// 正例: 按对齐从大到小排列, 省掉中间空洞 (16B)
pub const GoodLayout = extern struct {
    id: u64, // offset 0, 8B
    count: u32, // offset 8, 4B
    kind: u16, // offset 12, 2B
    tag: u8, // offset 14, 1B (+ 1B tail padding -> 16B)
};

comptime {
    std.debug.assert(@sizeOf(BadLayout) == 24);
    std.debug.assert(@sizeOf(GoodLayout) == 16);
    std.debug.assert(@offsetOf(GoodLayout, "id") == 0);
    std.debug.assert(@offsetOf(GoodLayout, "count") == 8);
    std.debug.assert(@offsetOf(GoodLayout, "kind") == 12);
    std.debug.assert(@offsetOf(GoodLayout, "tag") == 14);
}

// ---------------------------------------------------------------------------
// 2. 位域: packed struct 显式底层整数, 小端位序从 LSB 开始排列
// ---------------------------------------------------------------------------

/// 1 字节帧标志位: 位宽合计必须等于 backing int (u8)
pub const FrameFlags = packed struct(u8) {
    /// 第 0 位: 是否压缩
    compressed: bool = false,
    /// 第 1 位: 是否需要 ACK
    ack_required: bool = false,
    /// 第 2..3 位: 协议优先级 (0..3)
    priority: u2 = 0,
    /// 第 4..7 位: 保留位, 编码端应写 0
    reserved: u4 = 0,
};

comptime {
    std.debug.assert(@bitSizeOf(FrameFlags) == 8);
    std.debug.assert(@sizeOf(FrameFlags) == 1);
}

// ---------------------------------------------------------------------------
// 3. 零拷贝二进制帧协议 (大端序, 固定 12 字节头)
//
//    +--------+-------+------+--------+---------+--------+
//    | magic  | flags | type |  len   | payload | crc32  |
//    | 2B BE  |  1B   |  1B  | 4B BE  |  len B  | 4B BE  |
//    +--------+-------+------+--------+---------+--------+
//
//    magic 固定为 "ZN" (0x5A4E), crc32 覆盖除自身外的全部字节。
// ---------------------------------------------------------------------------

pub const frame_magic: u16 = 0x5A4E; // "ZN"
pub const header_len: usize = 8; // magic(2) + flags(1) + type(1) + len(4)
pub const trailer_len: usize = 4; // crc32(4)
pub const default_max_payload: usize = 64 * 1024;

pub const FrameType = enum(u8) {
    ping = 1,
    data = 2,
    close = 3,
};

pub const Frame = struct {
    flags: FrameFlags = .{},
    frame_type: FrameType,
    /// 解码时直接借用输入缓冲切片, 零堆分配
    payload: []const u8,
};

pub const DecodeError = error{
    TruncatedHeader,
    BadMagic,
    InvalidFrameType,
    ReservedBitsSet,
    PayloadTooLarge,
    IncompleteFrame,
    BadChecksum,
};

pub const EncodeError = Io.Writer.Error || error{PayloadTooLarge};

/// 编码一帧到 *Io.Writer; header 用固定数组一次性计算 CRC32
pub fn encodeFrame(
    writer: *Io.Writer,
    frame: Frame,
    max_payload: usize,
) EncodeError!void {
    if (frame.payload.len > max_payload) return error.PayloadTooLarge;
    if (frame.payload.len > std.math.maxInt(u32)) return error.PayloadTooLarge;

    // 显式逐字段写入大端字节, 不依赖宿主 CPU 字节序或 struct 填充
    var header: [header_len]u8 = undefined;
    mem.writeInt(u16, header[0..2], frame_magic, .big);
    header[2] = @bitCast(frame.flags);
    header[3] = @backingInt(frame.frame_type);
    mem.writeInt(u32, header[4..8], @intCast(frame.payload.len), .big);

    var crc = std.hash.Crc32.init();
    crc.update(&header);
    crc.update(frame.payload);

    var trailer: [trailer_len]u8 = undefined;
    mem.writeInt(u32, &trailer, crc.final(), .big);

    try writer.writeAll(&header);
    try writer.writeAll(frame.payload);
    try writer.writeAll(&trailer);
}

pub const DecodeResult = struct {
    frame: Frame,
    /// 本帧消费的总字节数, 粘包场景下调用方据此切片继续解下一帧
    consumed: usize,
};

/// 零拷贝解码一帧: input 可以包含多帧(粘包), 不修改也不拷贝 payload
pub fn decodeFrame(input: []const u8, max_payload: usize) DecodeError!DecodeResult {
    if (input.len < header_len) return error.TruncatedHeader;

    const magic = mem.readInt(u16, input[0..2], .big);
    if (magic != frame_magic) return error.BadMagic;

    const flags: FrameFlags = @bitCast(input[2]);
    // 严格校验保留位, 避免隐蔽的协议漂移
    if (flags.reserved != 0) return error.ReservedBitsSet;

    const frame_type = std.enums.fromInt(FrameType, input[3]) orelse return error.InvalidFrameType;

    const payload_len: usize = mem.readInt(u32, input[4..8], .big);
    if (payload_len > max_payload) return error.PayloadTooLarge;

    // 防 32 位平台或超大 length 下的加法溢出
    const total_len = std.math.add(usize, header_len + trailer_len, payload_len) catch {
        return error.PayloadTooLarge;
    };
    if (input.len < total_len) return error.IncompleteFrame;

    const header_and_payload = input[0 .. header_len + payload_len];
    const expected_crc = mem.readInt(u32, input[header_len + payload_len ..][0..trailer_len], .big);
    if (std.hash.Crc32.hash(header_and_payload) != expected_crc) {
        return error.BadChecksum;
    }

    return .{
        .frame = .{
            .flags = flags,
            .frame_type = frame_type,
            .payload = input[header_len..][0..payload_len],
        },
        .consumed = total_len,
    };
}

// ---------------------------------------------------------------------------
// 4. 测试: 布局、位域、零拷贝指针身份、粘包、各种坏帧
// ---------------------------------------------------------------------------

test "extern struct reordering removes padding" {
    try testing.expectEqual(@as(usize, 24), @sizeOf(BadLayout));
    try testing.expectEqual(@as(usize, 16), @sizeOf(GoodLayout));
    try testing.expectEqual(@as(usize, 8), @alignOf(GoodLayout));
}

test "packed struct bit layout matches LSB order" {
    const flags: FrameFlags = .{
        .compressed = true, // bit 0 -> 1
        .ack_required = false, // bit 1 -> 0
        .priority = 2, // bits 2..3 -> 0b10 << 2 = 8
        .reserved = 0,
    };
    try testing.expectEqual(@as(u8, 0b0000_1001), @as(u8, @bitCast(flags)));
    const decoded: FrameFlags = @bitCast(@as(u8, 0b0000_1001));
    try testing.expectEqual(flags, decoded);
}

test "encode and zero-copy decode round trip" {
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();

    const msg = "hello binary zig";
    try encodeFrame(&aw.writer, .{
        .flags = .{ .compressed = true, .priority = 3 },
        .frame_type = .data,
        .payload = msg,
    }, default_max_payload);

    const wire = aw.written();
    const res = try decodeFrame(wire, default_max_payload);
    try testing.expectEqual(wire.len, res.consumed);
    try testing.expectEqual(FrameType.data, res.frame.frame_type);
    try testing.expect(res.frame.flags.compressed);
    try testing.expectEqual(@as(u2, 3), res.frame.flags.priority);
    try testing.expectEqualStrings(msg, res.frame.payload);
    // 关键断言: payload 指针直接落在 wire 内部, 确实是零拷贝
    try testing.expectEqual(@intFromPtr(wire.ptr) + header_len, @intFromPtr(res.frame.payload.ptr));
}

test "sticky frames decode sequentially" {
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();

    try encodeFrame(&aw.writer, .{ .frame_type = .ping, .payload = "" }, default_max_payload);
    try encodeFrame(&aw.writer, .{ .frame_type = .data, .payload = "abc" }, default_max_payload);
    try encodeFrame(&aw.writer, .{ .frame_type = .close, .payload = "bye" }, default_max_payload);

    var rest = aw.written();
    const r1 = try decodeFrame(rest, default_max_payload);
    try testing.expectEqual(FrameType.ping, r1.frame.frame_type);
    rest = rest[r1.consumed..];

    const r2 = try decodeFrame(rest, default_max_payload);
    try testing.expectEqualStrings("abc", r2.frame.payload);
    rest = rest[r2.consumed..];

    const r3 = try decodeFrame(rest, default_max_payload);
    try testing.expectEqual(FrameType.close, r3.frame.frame_type);
    try testing.expectEqualStrings("bye", r3.frame.payload);
    rest = rest[r3.consumed..];

    try testing.expectEqual(@as(usize, 0), rest.len);
}

test "decode rejects corrupt and oversized frames" {
    // 1) 头部截断
    try testing.expectError(error.TruncatedHeader, decodeFrame("ZN", default_max_payload));

    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try encodeFrame(&aw.writer, .{ .frame_type = .data, .payload = "ok" }, default_max_payload);
    const buf = try testing.allocator.dupe(u8, aw.written());
    defer testing.allocator.free(buf);

    // 2) 半截帧
    try testing.expectError(error.IncompleteFrame, decodeFrame(buf[0 .. buf.len - 1], default_max_payload));

    // 3) 载荷超限
    try testing.expectError(error.PayloadTooLarge, decodeFrame(buf, 1));

    // 4) 篡改 payload -> CRC 失败
    buf[header_len] ^= 0xFF;
    try testing.expectError(error.BadChecksum, decodeFrame(buf, default_max_payload));
    buf[header_len] ^= 0xFF;

    // 5) 未知帧类型
    buf[3] = 99;
    try testing.expectError(error.InvalidFrameType, decodeFrame(buf, default_max_payload));
    buf[3] = @backingInt(FrameType.data);

    // 6) 保留位非零
    buf[2] = 0b1000_0000;
    try testing.expectError(error.ReservedBitsSet, decodeFrame(buf, default_max_payload));
    buf[2] = 0;

    // 7) 魔数错误
    buf[0] = 'X';
    try testing.expectError(error.BadMagic, decodeFrame(buf, default_max_payload));
}

test "unaligned readInt works safely on odd offsets" {
    // 即使从奇数偏移读取 u32, readInt 也按字节安全拼装, 不触发对齐 UB
    const raw = [_]u8{ 0xAA, 0x01, 0x02, 0x03, 0x04 };
    const unaligned = raw[1..5];
    try testing.expectEqual(@as(u32, 0x01020304), mem.readInt(u32, unaligned, .big));
    try testing.expectEqual(@as(u32, 0x04030201), mem.readInt(u32, unaligned, .little));
}
