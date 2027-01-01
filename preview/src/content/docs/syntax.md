---
title: "Zig 语法速查"
description: "高频语法与新版关键差异速查：控制流、错误、指针与 *anyopaque、packed/extern 内存布局、分配器、std.Io 与常用内建函数。"
---

> 本篇是速查片段集，部分示例省略了外围声明。完整可运行代码见仓库 `examples/src/`，其中 `examples/src/syntax.zig` 收录了本篇可独立验证的片段。

<div id="s1" class="legacy-anchor"></div>

## 1. CLI 与最小 `build.zig`

日常开发最常用的命令行与单可执行文件构建骨架：

```sh
zig run main.zig -- arg1 arg2          # 运行并传参
zig test foo.zig --test-filter add     # 过滤运行测试
zig build-exe main.zig -O fast         # 单文件编译（可选 -lc）
zig build run -- arg1                  # 运行构建产物
zig build -Doptimize=fast -Dtarget=aarch64-linux
zig fmt src/ && zig std                # 格式化 / 本地标准库文档
```

```zig
// build.zig
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs(); // 透传 `zig build run -- ...` 参数
    b.step("run", "Run app").dependOn(&run_cmd.step);

    const tests = b.addTest(.{ .root_module = exe.root_module });
    b.step("test", "Run tests").dependOn(&b.addRunArtifact(tests).step);
}
```

---

<div id="s2" class="legacy-anchor"></div>

## 2. 入口 `main(init)` 与标准输出

新版不再隐藏全局 I/O 和分配器，统一通过 `init: std.process.Init` 显式传入：

```zig
const std = @import("std");
const Io = std.Io;

pub fn main(init: std.process.Init) !void {
    const io = init.io;                   // I/O 句柄（文件/时间/随机/锁）
    const gpa = init.gpa;                 // 通用分配器（Debug/Safe 查泄漏）
    const arena = init.arena.allocator(); // 进程级 arena，勿手动 deinit

    // 1) 参数与环境变量
    const args = try init.minimal.args.toSlice(arena); // []const [:0]const u8
    const home = init.environ_map.get("HOME") orelse "";
    _ = .{ gpa, args, home };

    // 2) stderr 调试输出（无缓冲、忽略错误）
    std.debug.print("debug: {s}\n", .{"hi"});

    // 3) stdout 无缓冲直写
    try Io.File.stdout().writeStreamingAll(io, "raw\n");

    // 4) stdout 带缓冲格式化输出（流式句柄用 writerStreaming，必须 flush）
    var buf: [1024]u8 = undefined;
    var fw = Io.File.stdout().writerStreaming(io, &buf);
    const out = &fw.interface;
    defer out.flush() catch {};
    try out.print("hello {s} {d}\n", .{ "zig", 42 });
}
```

---

<div id="s3" class="legacy-anchor"></div>

## 3. 变量、特殊类型与运算

Zig 没有隐式窄化和未使用的局部变量，溢出行为也必须显式表达：

```zig
const a: i32 = 42;             // 不可变；非 void 返回值/变量必须使用或 `_ = x;`
var b: u8 = 250;               // 可变；不允许遮蔽外层同名变量
const nothing: void = {};      // 唯一值是 {}；零位无符号整数用 u0（无 i0）
const uninit: u8 = undefined;  // 读 = UB（安全模式不保证总能拦住）
_ = .{ a, nothing, uninit };

// 溢出行为：默认 panic(debug/safe) / UB(fast/small)
b +%= 10;                                      // wrapping: 4（同 -% *%）
const sat = @as(u8, 250) +| 10;                // saturating: 255（同 -| *|）
const ov = @addWithOverflow(@as(u8, 250), 10); // .{ 4, 1 }
const safe = try std.math.add(u8, 200, 10);    // 溢出返回 error.Overflow

// 显式转换（无隐式窄化；print 元组内无推断目标需加 @as）
const n: i32 = -7;
const u: u64 = @intCast(@abs(n));
const f: f64 = @floatFromInt(u);
const i: u32 = @intFromFloat(f);
const tr: u8 = @truncate(@as(u32, 0x1234));    // 0x34
const bits: u32 = @bitCast(@as(f32, 1.0));     // 0x3f800000
const ceil_v = @divCeil(5, 3);                 // 2
_ = .{ sat, ov, safe, i, tr, bits, ceil_v };
```

几个常碰到的特殊类型：

| 类型 | 含义 | 常见用途 |
| --- | --- | --- |
| `noreturn` | 函数不会正常返回 | `unreachable`、`@panic`、`std.process.exit`、`return` |
| `anyerror` | 全局错误集的并集 | 通用错误日志/回调；库边界优先用显式错误集 |
| `comptime_int` / `comptime_float` | 编译期任意精度数 | 字面量默认类型，赋给具体类型时才做范围检查 |
| `type` | 类型本身的一等值 | 泛型参数 `fn Vec(comptime T: type) type` |

字面量写法（字符就是整数，浮点十六进制用 `p` 不用 `e`）：

```zig
const dec: u8 = 65;
const hex: u8 = 0x41;
const oct: u8 = 0o101;
const bin: u8 = 0b100_0001;      // 下划线只为可读，不改变值
const ch: u8 = 'A';              // 字符字面量就是整数 65
const cp: u21 = '\u{0041}';      // Unicode 码点，类型 u21
const big: u32 = 14_689_520;
const sci: f32 = 1.2e+3;         // 科学计数法
const hexf: f16 = 0x2A.F7p+3;    // 十六进制浮点，指数用 p
// 浮点类型：f16 / f32 / f64 / f80 / f128；超范围变 inf / -inf
const inf_v = std.math.inf(f64);
const nan_v = std.math.nan(f64);
_ = .{ dec, hex, oct, bin, ch, cp, big, sci, hexf, inf_v, nan_v };
```

「无值」的五种表达，别混用：

| 写法 | 含义 | 用在哪 |
| --- | --- | --- |
| `undefined` | 还没给值 | 占位待赋值；读它 = UB |
| `null` | 明确的「没有值」 | `?T` optional |
| `error.X` | 出错所以没值 | `E!T` error union |
| `void`（唯一值 `{}`） | 永远不会有值 | 无返回值的函数；零比特类型 |
| `noreturn` | 永远不返回 | `unreachable`、`@panic`、`std.process.exit` |

位运算与标志位（移位量类型是 `Log2Int(T)`，如 `u8` 的移位量是 `u3`；移位溢出在安全模式 panic）：

```zig
var flags: u8 = 0;
flags |= 1 << 3;                    // 置位 set
flags &= ~@as(u8, 1 << 3);         // 清位 clear（~ 是按位取反）
flags ^= 1 << 3;                    // 翻转 toggle
const on = flags & (1 << 3) != 0;   // 测试 test
// 运算符：& | ^ ~ << >>，复合赋值 &= |= ^= <<= >>=
// 相关内建：@clz @ctz @popCount @bitReverse @byteSwap @shlExact @shrExact
_ = on;
```

整数除法家族（负数时符号规则不同，别只记 `@divCeil`）：

```zig
_ = @divTrunc(-7, 2); // -3，向零截断
_ = @divFloor(-7, 2); // -4，向负无穷
_ = @divCeil(-7, 2);  // -3，向正无穷
_ = @rem(-7, 2);      // -1，余数符号随被除数（配 @divTrunc）
_ = @mod(-7, 2);      //  1，余数符号随除数（配 @divFloor）
```

隐式转换（coercion）只许**无损、变严**，窄化必须显式写 `@intCast` 等。高频规则：
`*u8` → `*const u8`（变严）、数值拓宽（`u8`→`u16`、`f16`→`f32`）、
数组指针 → 切片/多元素指针、`*T` → `*[1]T`、载荷或 `null` → `?T`、
载荷或 error → `E!T`、`undefined` → 任意类型、comptime 数 → 兼容的具体类型。

---

<div id="s4" class="legacy-anchor"></div>

## 4. 控制流、`switch` 与 `defer`

控制流本身都是表达式，配合捕获语法 `|v|` 直接解包 optional 和 error union：

```zig
// if / while / for 都是表达式
const msg = if (x > 0) "pos" else "non-pos";
if (maybe) |v| _ = v;
if (mayFail(5)) |v| { _ = v; } else |err| { std.debug.print("{t}\n", .{err}); }

// while 带继续表达式 / 捕获 optional
var i: usize = 0;
while (i < 5) : (i += 1) {}
while (iter.next()) |v| _ = v;

// for：值+下标 / range / 可变引用
for (items, 0..) |item, idx| _ = .{ item, idx };
for (0..3) |k| _ = k;
for (&arr) |*p| p.* += 1;

// 标签块 / 跳出外层循环
const val = blk: { break :blk 42; };
outer: for (0..3) |r| {
    for (0..3) |c| if (r == c) break :outer;
}

// switch（必须穷举）+ labeled switch（continue 必须带操作数）
const kind = switch (x) {
    0 => "zero",
    1, 2, 3 => "small",
    4...9 => "mid",
    else => "big",
};
sw: switch (state) {
    0 => continue :sw 1,
    1 => {},
    else => {},
}

// inline else：编译期把每个分支展开，适合 tagged union 统一处理不同载荷类型
const Val = union(enum) { int: i32, float: f64 };
fn printVal(v: Val) void {
    switch (v) {
        inline else => |num| std.debug.print("{d}\n", .{num}),
    }
}

// defer (LIFO) / errdefer（仅出错返回时执行）
fn work(gpa: std.mem.Allocator, fail: bool) !void {
    const buf = try gpa.alloc(u8, 16);
    defer gpa.free(buf);
    errdefer std.debug.print("failed\n", .{});
    if (fail) return error.Boom;
}
work(gpa, true) catch |err| std.debug.print("{t}\n", .{err});
```

循环也是表达式：`break` 带值就是循环的值，正常跑完没 `break` 才走 `else`。
不写 `else` 时隐含 `else void`，把循环当值用会直接编译报错。

```zig
const found = for ([_]u8{ 1, 2, 3 }) |v| {
    if (v == 2) break v;
} else 0; // found == 2；找不到时是 0
const x = while (false) break 1 else 9; // x == 9

// 标签 continue：跳到外层循环的下一轮（while 的继续表达式照常执行）
outer2: for (0..3) |_| {
    for (0..3) |j| if (j == 1) continue :outer2;
}

// for 多对象并行迭代（长度须一致）；无界 range 只能和有界对象配对，常作起始下标
const arr_a = [_]u8{ 1, 2, 3 };
const arr_b = [_]u8{ 10, 20, 30 };
for (arr_a, arr_b, 500..) |va, vb, idx| _ = .{ va, vb, idx };
_ = .{ found, x };
```

---

<div id="s5" class="legacy-anchor"></div>

## 5. 函数与 C ABI

泛型靠 `comptime T: type` 或 `anytype`，与 C 互通靠 `extern` / `export` / `callconv(.c)`：

```zig
fn add(a: i32, b: i32) i32 { return a + b; }
fn max(comptime T: type, a: T, b: T) T { return if (a > b) a else b; }
fn printLen(x: anytype) void { std.debug.print("{d}\n", .{x.len}); }
noinline fn slowPath() void {} // 禁止内联（减小热路径体积/方便栈帧排查）

// 多返回值（匿名 struct / tuple）
fn divmod(a: u32, b: u32) struct { u32, u32 } { return .{ a / b, a % b }; }
const q, const r = divmod(7, 2);

// 函数指针
const Fn = *const fn (i32, i32) i32;
const fp: Fn = &add;

// C ABI
extern fn abs(x: c_int) c_int;
export fn zig_add(a: c_int, b: c_int) c_int { return a + b; }
fn cb() callconv(.c) void {}
```

---

<div id="s6" class="legacy-anchor"></div>

## 6. 错误与 Optional

错误不是异常，而是返回值的一部分；`?T` 表示“可能有值或为 `null`”，对指针 `?*T` 零额外开销：

```zig
const MyErr = error{ NotFound, Denied };
fn find(x: i32) MyErr!i32 {
    if (x < 0) return error.Denied;
    if (x == 0) return error.NotFound;
    return x;
}

const v1 = try find(1);                // 向上传递错误
const v2 = find(0) catch 99;           // 默认值
const v3 = find(0) catch |err| switch (err) {
    error.NotFound => 0,
    error.Denied => unreachable,
};
// 格式化：{t} 打印错误名，{!} 打印 error union
std.debug.print("{t} {s} {!}\n", .{ error.NotFound, @errorName(error.NotFound), find(0) });

// Optional
var opt: ?i32 = null;
const a = opt orelse 0;
if (opt) |v| _ = v;
opt = 7;
const b = opt.?;                       // 确认非 null 后再解包，否则 panic
std.debug.print("{?d}\n", .{opt});
```

错误集可以合并，函数也可以推断错误集（库代码优先显式写全，推断集会随实现漂移）：

```zig
const IoErr = error{ NotFound, Denied };
const NetErr = error{Timeout};
const AllErr = IoErr || NetErr; // 合并：三者都在 AllErr 里
fn inferred() !void {           // !T = 推断错误集，return 什么 error 就含什么
    return error.Timeout;
}
_ = inferred() catch {};
```

---

<div id="s7" class="legacy-anchor"></div>

## 7. 复合类型：数组、切片、`struct`、`enum` 与 `union`

日常 90% 的数据结构都由这几类值类型拼出来；需要控制字节布局时见下一节：

```zig
// 数组、切片、哨兵字符串
var arr = [_]i32{ 1, 2, 3 };
const zeros: [8]u8 = @splat(0);        // 数组重复初始化
var start: usize = 1; _ = &start;
const sub = arr[start..][0..2];        // 类型为 *[2]i32（防 a+b 溢出）
const s: []const u8 = "hello";         // 字面量是 *const [5:0]u8，不可赋给 []u8
const z: [:0]const u8 = "hi";          // z[2] == 0
const cs: [*:0]const u8 = "c";         // C 字符串，转切片用 std.mem.span(cs)
const joined = "a" ++ "b";             // 编译期拼接

// struct / tuple / 命名空间
const Point = struct {
    x: i32 = 0,
    y: i32 = 0,
    const Self = @This();
    pub fn move(self: *Self, dx: i32) void { self.x += dx; }
};
const t = .{ 10, "hi" };
const n, const str = t;

// enum（与底层整数互转用 @backingInt / @fromBackingInt）
const Color = enum(u8) { red = 1, green, blue };
const c: Color = .green;
const raw: u8 = @backingInt(c);
const c2: Color = @fromBackingInt(3);

// tagged union（切换非活跃字段需整体赋值，或 switch 捕获指针原地改）
const Shape = union(enum) {
    circle: f64,
    rect: struct { w: f64, h: f64 },
    none,
};
var sh: Shape = .{ .circle = 2.0 };
switch (sh) {
    .circle => |*rad| rad.* *= 2,
    .rect => |rect| _ = rect.w * rect.h,
    .none => {},
}

// 编译期已知长度的切片可直接解引用或隐式转数组指针
const fixed_slice: []const u16 = &.{ 1, 2, 3 };
const arr_copy: [3]u16 = fixed_slice.*;
const arr_ptr: *const [3]u16 = fixed_slice;
_ = .{ arr_copy, arr_ptr };

// 向量（SIMD）
const Vec4 = @Vector(4, f32);
const max_diff = @reduce(.Max, @abs(Vec4{ 1, 5, 2, 4 } - Vec4{ 1, 2, 3, 4 }));
_ = max_diff;
```

哨兵类型全家：哨兵值不计入 `len`，但保证 `s[s.len]` 就是哨兵。转成普通切片会丢掉哨兵信息，
想恢复要 `@ptrCast` 回哨兵类型（前提是你确信哨兵还在原地）。

```zig
const sarr: [2:0]u8 = .{ 'h', 'i' };   // 哨兵数组
const sslc: [:0]const u8 = "hi";       // 哨兵切片，sslc[2] == 0
const sptr: [*:0]const u8 = sslc.ptr;  // 哨兵多元素指针（C 字符串）
_ = .{ sarr, sptr };
```

引号标识符 `@"..."`：关键字、带空格或以数字开头的名字都能当标识符，
读 `@typeInfo` 结果（如 `.@"struct"`）、JSON 字段名撞关键字时必备。

```zig
const Weird = struct { @"error": u8 = 1, @"55_cows": u8 = 55 };
const weird: Weird = .{};
_ = .{ weird.@"error", weird.@"55_cows" };
```

匿名结构体 / 元组 / 匿名列表的区别在**结果位置推断**——有没有目标类型，结果完全不同：

```zig
const anon = .{ .x = 1, .y = 2 };     // 匿名结构体字面量
const tuple = .{ false, @as(u32, 15) }; // 元组，字段名是 "0" "1"，用 tuple[1] 取
const list: [3]u32 = .{ 10, 20, 30 }; // 有数组目标类型：匿名列表
const not_arr = .{ 10, 20, 30 };      // 无目标类型：是元组，不是数组！
_ = .{ anon, tuple, list, not_arr };
```

---

<div id="layout" class="legacy-anchor"></div>

## 8. 内存布局：`packed struct`、`extern struct` 与 `opaque`

普通 `struct` 的字段顺序由编译器自由重排。只有对接 **C ABI、二进制协议、硬件寄存器** 或需要 **不透明句柄** 时，才显式指定布局：

| 类型 | 布局保证 | 常见场景 |
| --- | --- | --- |
| `struct` | 无（编译器自由重排省空间） | 绝大多数业务代码 |
| `extern struct` | 遵循 C ABI 字段顺序与对齐填充 | 调 C 库、FFI 结构体 |
| `packed struct(T)` | 无填充，字段按 LSB-first 紧排在整数 `T` 内 | 标志位、寄存器、紧凑组合键（可直接做 `AutoHashMap` key） |
| `opaque {}` | 大小未知，禁止按值实例化，只能用 `*T` 传递 | 隐藏 C 句柄或实现细节（如 `*anyopaque` 的具名替代） |

```zig
// packed struct：位宽之和必须等于底层整数；用 @bitCast 与整数互转
const Flags = packed struct(u16) {
    a: u4,  // bit 0..3（LSB-first）
    b: u4,  // bit 4..7
    c: u8,  // bit 8..15
};
const packed_bits: u16 = @bitCast(Flags{ .a = 1, .b = 2, .c = 3 });
const flags_back: Flags = @bitCast(packed_bits);

// extern struct：可配合 @sizeOf / @alignOf / @offsetOf 检查填充
const PointC = extern struct { x: c_int, y: c_int };
const sz = @sizeOf(PointC);
const al = @alignOf(PointC);
const off_y = @offsetOf(PointC, "y");

// opaque {}：类型安全的 C 不透明句柄
const Handle = opaque {};
extern fn open_handle() ?*Handle;
extern fn close_handle(h: *Handle) void;

// align(N)：指定变量/字段/指针的字节对齐
var cache_line: [64]u8 align(64) = @splat(0);
const ptr_u64: *align(1) const u64 = @ptrCast(&PointC{ .x = 1, .y = 2 });
_ = .{ flags_back, sz, al, off_y, cache_line, ptr_u64 };
```

> 别直接把未校验的网络字节强转成结构体指针——对齐和字节序都会翻车，纯字节解析优先用 `std.mem.readInt` / `writeInt`（详见 [二进制协议与内存布局](/znotes/advanced/binary-layout/)）。

`packed union` 是 `packed struct` 的另一半：各字段位宽必须相等、没有 tag、按位模式比较，
任意字段都可读，适合类型安全的位重解释。`@bitSizeOf(T)` 查位宽（`@sizeOf` 是字节数）。

```zig
const PackedU = packed union { a: u8, b: i8 };
var pu: PackedU = .{ .a = 0xff };
_ = pu.b; // -1：同一批位，换个类型看
_ = @bitSizeOf(PackedU); // 8
```

---

<div id="pointers" class="legacy-anchor"></div>

## 9. 指针、修饰符与 `*anyopaque` 类型擦除

| 写法 | 含义 | 说明 |
| --- | --- | --- |
| `*T` / `*const T` | 单元素指针 | 解引用 `ptr.*`；不可为 `null` |
| `?*T` | 可空指针 | 零开销（用 `0` 表示 `null`） |
| `[*]T` / `[*]const T` | 多元素指针 | 未知长度，支持 `ptr[i]`，无边界检查 |
| `[*:0]T` | 哨兵多元素指针 | 以 `0` 结尾（C 字符串），转切片用 `std.mem.span` |
| `[*c]T` | C 指针 | 可空、可索引、兼容 C 互操作；Zig 代码里尽快转成切片或 `*T` |
| `[]T` / `[]const T` | 切片 | 指针 + 长度，日常首选 |
| `*[N]T` | 定长数组指针 | 可隐式转 `[]T` 或 `[*]T` |
| `*anyopaque` / `?*anyopaque` | 类型擦除指针 | 等价 C 的 `void *`；不能直接解引用，配合函数指针做接口/回调 |
| `align(N)` / `allowzero` / `volatile` | 指针修饰符 | 分别表示对齐要求、允许地址 0、禁止编译器优化读写（MMIO） |

指针的 `const` 有两层，别混：`const p: *u8` 是指针本身不能改指向（但能改 `p.*`）；
`p: *const u8` 是指向的值不能改（但 `p` 能改指向别处）。函数参数同理，参数本身永远不可变。

<div id="anyopaque" class="legacy-anchor"></div>

### `*anyopaque` 与接口（vtable）模式

Zig 没有 `interface`/`trait` 关键字。标准库里的 `std.mem.Allocator` 和 `std.Io` 用的都是 **“上下文 `*anyopaque` + 函数指针”**。需要编译期多态时用 `anytype`，需要运行时异构集合/回调时才用 `*anyopaque`：

```zig
const Greeter = struct {
    ctx: *anyopaque,
    say_fn: *const fn (ctx: *anyopaque) void,

    pub fn say(self: Greeter) void {
        self.say_fn(self.ctx);
    }
};

const Bot = struct {
    id: u32,
    fn say(ctx: *anyopaque) void {
        // 先 @alignCast 恢复对齐，再 @ptrCast 恢复真实类型
        const self: *Bot = @ptrCast(@alignCast(ctx));
        std.debug.print("bot #{d}\n", .{self.id});
    }
};

var bot: Bot = .{ .id = 7 };
const g: Greeter = .{ .ctx = &bot, .say_fn = Bot.say };
g.say();
```

<div id="field-parent-ptr" class="legacy-anchor"></div>

### `@fieldParentPtr`：从成员指针反推宿主结构体

写侵入式链表或事件监听器时很常用——结果类型决定宿主类型：

```zig
const Node = struct { next: ?*Node = null };
const Item = struct { value: i32, node: Node = .{} };

var item: Item = .{ .value = 42 };
const nptr: *Node = &item.node;
const parent: *Item = @fieldParentPtr("node", nptr);
_ = parent.value;
```

---

<div id="s8" class="legacy-anchor"></div>

## 10. 分配器与容器

Zig 的内存策略是**按生命周期选分配器**：

| 场景 | 选型 |
| --- | --- |
| 写库 | 参数接收 `std.mem.Allocator` |
| 单测 / 测 OOM | `std.testing.allocator` / `std.testing.FailingAllocator` |
| 上限已知 | `std.heap.FixedBufferAllocator`（栈数组，零堆分配） |
| 栈优先不够走堆 | `std.heap.BufferFirstAllocator` |
| CLI / 帧级批量释放 | `init.arena.allocator()` 或 `std.heap.ArenaAllocator` |
| Debug / Safe 通用 | `init.gpa` 或 `std.heap.SafeAllocator` |
| ReleaseFast / libc | `std.heap.smp_allocator` / `std.heap.c_allocator`（后者需 `-lc` 或 `link_libc = true`） |

```zig
// 1) 基础分配与格式化
const buf = try gpa.alloc(u8, 64);         defer gpa.free(buf);
const dup = try gpa.dupe(u8, "hi");        defer gpa.free(dup);
const obj = try gpa.create(i32);           defer gpa.destroy(obj);
const msg = try gpa.print("x={d}", .{42}); defer gpa.free(msg);
const cstr = try gpa.dupeSentinel(u8, "hi", 0); defer gpa.free(cstr);

// 2) BufferFirstAllocator
var sbuf: [256]u8 = undefined;
var bfa: std.heap.BufferFirstAllocator = .init(&sbuf, gpa);
const mem = try bfa.allocator().alloc(u8, 16);
defer bfa.allocator().free(mem);

// 3) ArrayList（默认非托管，每步显式传同一个 gpa）
var list: std.ArrayList(i32) = .empty;
defer list.deinit(gpa);
try list.append(gpa, 1);
try list.appendSlice(gpa, &.{ 2, 3 });
const last: ?i32 = list.last();
if (list.lastPtr()) |p| p.* += 1;
_ = list.pop();
const owned = try list.toOwnedSlice(gpa); defer gpa.free(owned);

// 4) HashMap（托管版 init 传 gpa；字符串 key 不拷贝）
var map = std.StringHashMap(i32).init(gpa);
defer map.deinit();
try map.put("a", 1);
const gop = try map.getOrPut("b");
if (!gop.found_existing) gop.value_ptr.* = 2;
var it = map.iterator();
while (it.next()) |e| std.debug.print("{s}={d}\n", .{ e.key_ptr.*, e.value_ptr.* });

// 5) 动态拼字符串：Writer.Allocating
var aw: Io.Writer.Allocating = .init(gpa);
defer aw.deinit();
try aw.writer.print("n={d}", .{1});
const out_str = aw.written();
```

---

<div id="s9" class="legacy-anchor"></div>

## 11. 字符串与格式化

字符串本质就是 `[]const u8`，切分和查找默认零分配（返回子切片视图）：

```zig
// std.mem
const t = std.mem.trim(u8, "  zig  ", " ");
_ = std.mem.eql(u8, t, "zig");
_ = std.mem.find(u8, t, "ig");                     // ?usize
var tok = std.mem.tokenizeScalar(u8, "a  b", ' '); // 跳过空段；保留空段用 splitScalar
while (tok.next()) |p| _ = p;
var tok_any = std.mem.tokenizeAny(u8, "a,b;c", ",;"); // 分隔符集合，任一字符都切
while (tok_any.next()) |p| _ = p;
const j = try std.mem.join(gpa, "-", &.{ "a", "b" }); defer gpa.free(j);

// 解析与格式化到固定缓冲
const num = try std.fmt.parseInt(i32, "123", 10);
var fbuf: [64]u8 = undefined;
const fs = try std.mem.print(&fbuf, "{d:0>4} {d:.2} {x} {b}", .{ 7, 3.14159, 255, 5 });

// 自定义格式化（用 {f} 调用）
const Vec2 = struct {
    x: i32, y: i32,
    pub fn format(self: Vec2, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("({d},{d})", .{ self.x, self.y });
    }
};
std.debug.print("{f}\n", .{Vec2{ .x = 1, .y = 2 }});
```

常用说明符：`{}` 默认（**禁用于 slice/array**）| `{d}` 十进制 | `{s}` 字符串 | `{t}` enum/error/union 标签 | `{x}`/`{o}`/`{b}` 进制 | `{c}`/`{u}` 字符/码点 | `{?}` optional | `{!}` error union | `{*}` 指针 | `{any}` 任意 | `{f}` 自定义 | `{q}`/`{qf}` 转义引号 | `{B}`/`{Bi}` 字节大小。

多行字符串用 `\\` 开头逐行写，**无转义处理**，引号和反斜杠直接写，适合贴模板/JSON/SQL：

```zig
const tmpl =
    \\第一行 "引号" 直接写
    \\第二行
;
_ = tmpl;
```

格式化对齐语法是 `{[spec]:[fill][align][width].[precision]}`，align 为 `<` 左 / `>` 右 / `^` 居中：

```zig
std.debug.print("{d:>3}|{s:*^7}|{x:0>4}\n", .{ 7, "hi", 0x1a });
// 输出：  7|**hi***|001a
```

---

<div id="s10" class="legacy-anchor"></div>

## 12. 文件与 stdin（`std.Io`）

所有文件/流操作都要显式传 `io`，带缓冲的 `Writer` 必须主动 `flush()`：

```zig
const cwd = Io.Dir.cwd();

// 整文件读写
try cwd.writeFile(io, .{ .sub_path = "a.txt", .data = "hi\n" });
const all = try cwd.readFileAlloc(io, "a.txt", gpa, .limited(1 << 20));
defer gpa.free(all);

// 流式写
{
    var f = try cwd.createFile(io, "b.txt", .{});
    defer f.close(io);
    var wbuf: [256]u8 = undefined;
    var fw = f.writer(io, &wbuf);
    try fw.interface.print("line {d}\n", .{1});
    try fw.interface.flush();
}

// 按行读（takeDelimiter EOF 返回 null；Exclusive 返回 error.EndOfStream）
{
    var f = try cwd.openFile(io, "b.txt", .{});
    defer f.close(io);
    var rbuf: [256]u8 = undefined;
    var fr = f.reader(io, &rbuf);
    while (try fr.interface.takeDelimiter('\n')) |line| {
        std.debug.print("{s}\n", .{line});
    }
}

// stdin
var sbuf: [1024]u8 = undefined;
var stdin = Io.File.stdin().readerStreaming(io, &sbuf);
while (try stdin.interface.takeDelimiter('\n')) |line| _ = line;
```

> **`takeDelimiter` 的行长上限就是 reader buffer 大小**：超长行返回 `error.StreamTooLong` 且 reader 不前进，直接重试会死循环。处理方式见 [std.Io 专题](/znotes/stdlib/io/#files)。返回的切片不含 `\n`，但 CRLF 会保留 `\r`，且下一次读取前就会被覆盖。

---

<div id="s11" class="legacy-anchor"></div>

## 13. JSON 与测试

```zig
const User = struct { name: []const u8, age: u32 };

// 反序列化（parsed 自带 Arena，defer parsed.deinit() 一次释放）
const parsed = try std.json.parseFromSlice(User, gpa, "{\"name\":\"bob\",\"age\":20}", .{});
defer parsed.deinit();
// 动态 JSON：std.json.parseFromSlice(std.json.Value, ...) -> parsed.value.object.get("k")

// 序列化
const json = try std.json.Stringify.valueAlloc(gpa, User{ .name = "tom", .age = 18 }, .{});
defer gpa.free(json);
```

```zig
const testing = std.testing;

test "basic + leak + io" {
    try testing.expectEqual(@as(i32, 4), 2 + 2);
    try testing.expectEqualStrings("hi", "hi");
    const fail: error{Nope}!u8 = error.Nope;
    try testing.expectError(error.Nope, fail);

    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(testing.allocator); // 泄漏会让测试失败
    try list.append(testing.allocator, 'a');

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a", .data = "ok" });
}
```

---

<div id="s12" class="legacy-anchor"></div>

## 14. `comptime`、泛型与反射

Zig 没有宏和独立模板语言，泛型与代码生成都直接写普通 Zig 代码在编译期执行：

```zig
// 泛型
fn Stack(comptime T: type) type {
    return struct {
        items: std.ArrayList(T) = .empty,
        const Self = @This();
        pub fn push(self: *Self, gpa: std.mem.Allocator, v: T) !void { try self.items.append(gpa, v); }
        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void { self.items.deinit(gpa); }
    };
}

// @typeInfo 为 SoA 风格
fn dump(value: anytype) void {
    const info = @typeInfo(@TypeOf(value)).@"struct";
    inline for (info.field_names, 0..) |name, i| {
        _ = info.field_types[i];
        std.debug.print("{s}={any}\n", .{ name, @field(value, name) });
    }
}

// 常用编译期信息与属性
const raw_bytes = @embedFile("data.txt");
const builtin = @import("builtin");
if (comptime builtin.target.cpu.arch == .aarch64) {}
const is_debug = builtin.mode == .debug; // .debug/.safe/.fast/.small
threadlocal var tls_counter: u32 = 0;    // 线程局部存储（linksection 可指定链接段）
_ = .{ raw_bytes, is_debug, tls_counter };
```

`comptime var` 是编译期可变变量，配 `inline while` 能在编译期跑状态机；
`comptime` 还能强制表达式/块在编译期求值：

```zig
comptime var cv: u8 = 0;
comptime var total: u8 = 0;
inline while (cv < 3) : (cv += 1) total += cv; // total == 3，编译期算完
const forced = comptime blk: { break :blk total * 2; };
_ = forced;

// @tagName：enum/union 变体名转字符串（打印优先用 {t}，需要字符串值时用它）
const Animal = enum { Mouse, Llama };
_ = @tagName(Animal.Llama); // "Llama"
// std.fmt.comptimePrint：编译期拼字符串，常配 @compileError 给出带参数的报错
_ = std.fmt.comptimePrint("n={d}", .{42});
```

---

<div id="builtins" class="legacy-anchor"></div>

## 15. 常用内建函数速查

| 类别 | 内建函数 | 一句话说明 |
| --- | --- | --- |
| 类型与转换 | `@as(T, v)` / `@intCast` / `@truncate` | 标注类型 / 安全整型转换 / 截断高位 |
| | `@floatFromInt` / `@intFromFloat` | 整数与浮点互转 |
| | `@backingInt` / `@fromBackingInt` | 枚举与底层整数互转 |
| | `@bitCast` / `@errorCast` | 按逻辑位模式重解释（不用于 `extern`）/ 窄化错误集 |
| 内存与指针 | `@sizeOf` / `@alignOf` / `@offsetOf` | 编译期查字节大小、对齐要求、字段偏移 |
| | `@ptrCast` / `@alignCast` | 改指针类型 / 提升对齐（Debug/Safe 运行时断言） |
| | `@intFromPtr` / `@ptrFromInt` | 指针与 `usize` 互转（地址算术/诊断） |
| | `@fieldParentPtr("f", ptr)` | 由成员指针反推宿主结构体指针 |
| 反射与元编程 | `@This()` / `@TypeOf` / `@typeInfo` / `@typeName` | 当前类型 / 推断类型 / 类型元数据 / 类型名 |
| | `@field` / `@hasField` / `@hasDecl` | 按名访问字段 / 判断字段或 `pub` 声明是否存在 |
| | `@embedFile` / `@import` | 编译期嵌入文件字节 / 导入模块 |
| 诊断与控制 | `@src()` / `@panic` | 当前源码位置（文件/行/函数）/ 触发 panic |
| 数学 | `@sqrt` / `@sin` / `@cos` / `@exp` / `@log` | 浮点数学（参数与返回同类型） |
| | `@floor` / `@ceil` / `@round` / `@trunc` | 向下/向上/四舍五入/向零取整 |
| | `@min` / `@max` / `@clamp` / `@abs` | 最小/最大/夹取范围/绝对值 |
| | `@divTrunc` / `@divFloor` / `@divCeil` / `@rem` / `@mod` | 整数除法与余数，负数符号规则见第 3 节 |
| 位运算 | `@clz` / `@ctz` / `@popCount` | 前导零/尾随零/置位数 |
| | `@bitReverse` / `@byteSwap` / `@bitSizeOf` | 位反转/字节序翻转/类型位宽 |
| | `@compileError` / `@compileLog` | 编译期报错 / 打印调试值（提交前删掉） |

---

<div id="s13" class="legacy-anchor"></div>

## 16. C 互操作

少量 C 函数直接 `extern` 声明；完整 C 头文件推荐通过 `translate-c` 依赖引入（详见 [build.zig 专题](/znotes/advanced/build-zig/#c-interop)）：

```zig
// 方案 1：直接 extern / std.c（编译加 -lc 或 build.zig 里 link_libc = true）
extern fn abs(x: c_int) c_int;
_ = std.c.printf("abs=%d\n", abs(-3));
const mem = std.c.malloc(16) orelse return error.OutOfMemory;
defer std.c.free(mem);
```

```sh
# 方案 2（推荐）：引入外部包 translate-c
zig fetch --save git+https://codeberg.org/ziglang/translate-c#zig-0.17.x
```

```zig
// build.zig 中使用 translate-c
const dep = b.dependency("translate_c", .{});
const t: @import("translate_c").Translator = .init(dep, .{
    .c_source_file = b.path("src/c.h"),
    .target = target,
    .optimize = optimize,
});
// exe.root_module.addImport("c", t.mod);
// exe.root_module.addCSourceFile(.{ .file = b.path("src/helper.c"), .flags = &.{"-std=c11"} });
// exe.root_module.linkSystemLibrary("m", .{});
```

---

<div id="s14" class="legacy-anchor"></div>

## 17. 并发、原子、随机与时间

锁、休眠、时钟和安全随机都已收进 `std.Io`：

```zig
var counter = std.atomic.Value(u32).init(0);
var mutex: Io.Mutex = .init;

fn worker(io: Io) void {
    _ = counter.fetchAdd(1, .monotonic); // 原子序小写
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
}

// 线程
const t = try std.Thread.spawn(.{}, worker, .{io});
t.join();

// 伪随机 & 安全随机
var prng: std.Random.DefaultPrng = .init(12345);
const dice = prng.random().intRangeAtMost(u8, 1, 6);
var src: std.Random.IoSource = .{ .io = io };
const token = src.interface().int(u64); // 安全随机；固定种子 PRNG 只适合可复现场景

// 时间与日志
const now_s = Io.Clock.now(.real, io).toSeconds();
try io.sleep(.fromMilliseconds(10), .awake);
std.log.info("dice={d} now={d}", .{ dice, now_s }); // token 等密钥材料绝不打日志
_ = token;
```

结构化并发走 `std.Io`，不用手搓线程池。速查只记入口，细节见
[std.Io 结构化并发与取消模型](/znotes/advanced/std-io-concurrency/)：

| API | 一句话定位 |
| --- | --- |
| `io.async(fn, args)` | 启动任务，可能并发也可能同步执行；返回 Future |
| `io.concurrent(fn, args)` | 保证独立并发单元，可能返回 `error.ConcurrencyUnavailable` |
| `fut.await(io)` / `fut.cancel(io)` | 等结果 / 请求取消并等它停下 |
| `Io.Group` | 一批无返回值任务，整体 await/cancel |
| `Io.Select(T)` | 多路竞速，按完成顺序收结果 |
| `Io.Queue(T)` | 有界 FIFO 通道，任务间传数据 |

铁律：启动 Future 后立刻挂 `defer _ = fut.cancel(io);`，防止提前 `return` 泄漏未完成任务；
取消发生在取消点（能返回 `error.Canceled` 的 Io 调用），不是强杀。

---

<div id="s15" class="legacy-anchor"></div>

## 18. 高频易错点

1. **格式符**：slice/array 不能用 `{}`（用 `{s}` 或 `{any}`）；error/enum 用 `{t}`。
2. **类型推断**：`@intCast` / `@bitCast` / `@truncate` 放在 `print` 元组里必须套 `@as(T, ...)`。
3. **切片防溢出**：优先 `a[start..][0..len]`，别写 `a[start .. start + len]`。
4. **生命周期**：`StringHashMap` 不拷贝 key；`std.process.exit()` 不跑 `defer` 也不 `flush()`。
5. **容器传参**：`ArrayList` 需每步传同一个 `gpa`；`HashMap` 托管版 `init(gpa)`。
6. **指针还原与位域**：`*anyopaque` 还原通常写 `@ptrCast(@alignCast(ctx))`；`packed struct` 内部总是 LSB-first 排列。
7. **顶层声明**：顶层 `const x = blk: { ... }` 本身就是 comptime，别加多余的 `comptime` 关键字。
8. **`containsAtLeastScalar` 参数顺序**：元素在前、数量在后 → `(u8, "aa", 'a', 1)`。
9. **`@hasDecl`**：仅对 `pub` 声明返回 `true`（同文件私有声明返回 `false`）。
