---
title: "std.Io：stdout 缓冲、内存流与文件读写"
description: "搞懂 Zig 新 I/O 抽象：stdout 缓冲、内存 Writer（fixed/Allocating）以及文件整读与流式按行读取。"
---

## 1. 核心原理：为什么到处都要传 `io`？

Zig 0.16+ 把几乎所有可能阻塞或依赖外部环境的能力（文件、网络、时钟、随机、锁）都收束到了 **`std.Io` 接口** 里。

- **没有隐式全局 I/O**：函数签名里一眼就能看出它会不会做 I/O，和“显式传 `Allocator`”是同一套哲学。
- **可替换后端**：业务代码只依赖 `Io` 接口，底层可以在阻塞、异步或测试桩之间切换，而不用重写逻辑。
- **显式缓冲**：`Writer` / `Reader` 自己拿着你给的 buffer，**少系统调用、无隐藏堆分配**。

## 2. stdout：直写 vs 带缓冲 Writer

```zig
pub fn main(init: std.process.Init) !void {
    const io = init.io;

    // 1) 无缓冲直写：适合一次性吐出字符串
    try Io.File.stdout().writeStreamingAll(io, "hello raw\n");

    // 2) 带缓冲格式化输出：对 stdout/stderr/管道推荐用 writerStreaming。
    //    File.writer 是 positional（pwrite，偏移从 0 开始）：stdout 被重定向到
    //    文件时可能覆盖已有内容；writerStreaming 是顺序写，不碰偏移。
    var out_buf: [1024]u8 = undefined;
    var fw = Io.File.stdout().writerStreaming(io, &out_buf);
    const out = &fw.interface;
    try out.print("formatted: {d} + {d} = {d}\n", .{ 1, 2, 3 });
    try out.flush(); // 必须 flush！否则数据还留在用户态缓冲里（flush 只是交给 OS，不等于落盘，见踩坑 1）
}
```

> `std.debug.print(...)` 走的是 stderr、无缓冲且忽略写入错误，适合调试；**正式程序输出请用 `stdout`**。

## 3. 内存流：定长 `fixed` 与动态 `Allocating`

把内容格式化到内存里（拼字符串、组装 JSON/协议包），不用自己算字节数：

```zig
// A) 栈上定长缓冲：零堆分配，超长直接报错
var stack_buf: [64]u8 = undefined;
var fixed = Io.Writer.fixed(&stack_buf);
try fixed.print("id={d},tag={s}", .{ 42, "zig" });
const s1: []const u8 = fixed.buffered(); // "id=42,tag=zig"

// B) 动态扩容（类似 StringBuilder）：适合长度未知的输出
var aw: Io.Writer.Allocating = .init(gpa);
defer aw.deinit();
try aw.writer.print("dynamic len={d}", .{12345});
const s2: []const u8 = aw.written(); // "dynamic len=12345"
```

## 4. 文件读写：整读 vs 流式按行

小配置直接整读整写；大日志或数据文件流式按行读，别把内存吃爆——但注意下面 `takeDelimiter` 的写法有个前提：**单行必须能整个放进 reader buffer**，超长行会直接报错（见代码后说明）：

```zig
const cwd = Io.Dir.cwd();
const path = "znotes_io_demo.txt";

// 写入文件（自动创建/覆盖）
try cwd.writeFile(io, .{
    .sub_path = path,
    .data = "line1\nline2\nline3\n",
});
defer cwd.deleteFile(io, path) catch {};

// 1) 小文件整读：记得设上限，防止意外读到超大文件
const content = try cwd.readFileAlloc(io, path, gpa, .limited(1024 * 1024));
defer gpa.free(content);

// 2) 大文件按行流式读取
const file = try cwd.openFile(io, path, .{});
defer file.close(io);

var rbuf: [256]u8 = undefined;
var fr = file.reader(io, &rbuf);
const reader = &fr.interface;

while (try reader.takeDelimiter('\n')) |line| {
    // line 是指向 rbuf 的临时切片，只在下一次读之前有效，跨轮使用需要自己 dupe
    // CRLF 文件的行尾还会残留 '\r'（takeDelimiter 只去掉 '\n'），需要时 trimEnd
    std.debug.print("{s}\n", .{std.mem.trimEnd(u8, line, "\r")});
}
```

> ⚠️ **`takeDelimiter` 的行长上限 = reader buffer 大小。** 上面 `rbuf` 只有 256 字节，某一行（含 `\n`）放不进 buffer 时返回 `error.StreamTooLong`，而且 **reader 状态不前进**——catch 住之后原样重试会死循环。处理办法三选一：
>
> - **报错终止**：把 buffer 开到足够大（如 4KB/64KB），超限就当数据损坏直接返回错误，适合行长有界的协议/日志；
> - **跳过超长行**：catch `error.StreamTooLong` 后用 `try reader.discardDelimiterInclusive('\n')` 把这一行丢掉再继续；
> - **真·任意长行**：改用 `reader.streamDelimiter(&aw.writer, '\n')` 把一行流式写进 `Io.Writer.Allocating`（注意它不消费分隔符，读完要再 `discardDelimiterInclusive('\n')` 或 `toss(1)`），代价是每行一次堆分配，记得给总长封顶防 DoS。

## 5. 踩坑预警

1. **忘了 `flush()`**：带缓冲的 `File.Writer` 在退出函数或调用 `std.process.exit()` 时**不会自动 flush**，输出直接消失。注意 `flush()` 只是把用户态缓冲交给 OS，**不等于落盘**；真要断电耐久得再 `file.sync(io)`。
2. **`takeDelimiter` 行长上限与切片复用**：单行放不进 reader buffer 就 `error.StreamTooLong` 且 reader 不前进（重试死循环，处理办法见第 4 节）；返回切片下一轮会被覆盖，想存进列表/哈希表必须 `gpa.dupe(u8, line)`；CRLF 残留的 `\r` 要自己 trim。
3. **`readFileAlloc` 必须传容量策略**：写 `.limited(N)` 显式封顶，别无脑放大上限。
4. **`Io.Dir.cwd()` 不要 `close`**：它是特殊句柄（POSIX 上就是 `AT_FDCWD`），不是你打开的资源；只有自己 `openDir` 拿到的 `Dir` 才需要 `defer dir.close(io)`。
5. **目录遍历、重命名、复制与原子写**：已独立收拢到 [文件系统与路径](/stdlib/fs/)（记得遍历时加 `.iterate = true`）。
