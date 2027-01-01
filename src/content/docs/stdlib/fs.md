---
title: "文件系统与路径：Io.Dir、遍历、文件操作与原子写入"
description: "统一使用 std.Io.Dir.path 与 Io.Dir：目录创建、stat、迭代与递归 walk、重命名/复制/删除以及不留半截文件的原子写入。"
---

## 1. 路径操作先统一用 `std.Io.Dir.path`

路径拼接、取目录名、取扩展名这些纯字符串操作统一走 `std.Io.Dir.path`（旧版 `std.fs.path` 自 0.16 起已弃用），**不要手拼 `/`**，否则 Windows 上会踩分隔符的坑：

```zig
const std = @import("std");
const Io = std.Io;
const path = Io.Dir.path;

test "path helpers" {
    const gpa = std.testing.allocator;
    const joined = try path.join(gpa, &.{ "config", "app", "settings.json" });
    defer gpa.free(joined);
    const expected_join = "config" ++ path.sep_str ++ "app" ++ path.sep_str ++ "settings.json";
    try std.testing.expectEqualStrings(expected_join, joined);

    const resolved = try path.resolveAlloc(gpa, &.{ "config", "..", "data", "notes" });
    defer gpa.free(resolved);
    const expected_resolved = "data" ++ path.sep_str ++ "notes";
    try std.testing.expectEqualStrings(expected_resolved, resolved);

    const expected_dir = "config" ++ path.sep_str ++ "app";
    try std.testing.expectEqualStrings(expected_dir, path.dirname(joined).?);
    try std.testing.expectEqualStrings("settings.json", path.basename(joined));
    try std.testing.expectEqualStrings(".json", path.extension(joined));
    try std.testing.expect(path.isAbsolute(if (path.sep == '/') "/etc/hosts" else "C:\\hosts"));
    try std.testing.expect(!path.isAbsolute("config/app"));
}
```

- `path.join` 只做**朴素拼接**，不会处理 `..` 和 `.`；
- `path.resolveAlloc` 只做**纯词法规范化**，不访问磁盘、不解析符号链接，因此挡不住 symlink 穿越，不能拿它当安全校验；
- `path.extension` 返回值**带点**（`"main.zig"` → `".zig"`），隐藏文件 `.gitignore` 返回空串。

## 2. 目录创建、遍历、stat 与常用文件操作

所有文件系统操作都从 `Io.Dir.cwd()` 或已打开的目录句柄开始。遍历目录打开时必须加 `.iterate = true`；单层遍历用 `dir.iterate()`，递归遍历用 `dir.walk(gpa)`：

```zig
test "tmpDir file test with walk and stat" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "data/nested");
    try tmp.dir.writeFile(io, .{ .sub_path = "data/nested/a.txt", .data = "hello zig" });
    try tmp.dir.writeFile(io, .{ .sub_path = "data/b.txt", .data = "b" });

    const st = try tmp.dir.statFile(io, "data/nested/a.txt", .{});
    try std.testing.expectEqual(@as(u64, 9), st.size);
    try std.testing.expectEqual(Io.File.Kind.file, st.kind);

    const content = try tmp.dir.readFileAlloc(io, "data/nested/a.txt", gpa, .limited(1024));
    defer gpa.free(content);
    try std.testing.expectEqualStrings("hello zig", content);

    var dir = try tmp.dir.openDir(io, "data", .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(gpa);
    defer walker.deinit();

    var paths: std.ArrayList(u8) = .empty;
    defer paths.deinit(gpa);
    while (try walker.next(io)) |entry| {
        // entry.path 指向内部缓冲，下一轮会被覆盖，长期保存先 dupe
        try paths.appendSlice(gpa, entry.path);
        try paths.append(gpa, ';');
    }
    const expected_nested = "nested" ++ path.sep_str ++ "a.txt;";
    try std.testing.expect(std.mem.find(u8, paths.items, expected_nested) != null);
    try std.testing.expect(std.mem.find(u8, paths.items, "b.txt;") != null);
}
```

### 重命名、复制与删除（注意 `io` 参数位置）

`0.17` 里多数目录操作把 `io` 放在路径之前，但 **`rename` 和 `copyFile` 的 `io` 放在路径之后**：

```zig
test "dir rename, copyFile and delete" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "payload" });
    try tmp.dir.copyFile("a.txt", tmp.dir, "b.txt", io, .{});
    try tmp.dir.rename("b.txt", tmp.dir, "c.txt", io);

    const raw = try tmp.dir.readFileAlloc(io, "c.txt", gpa, .limited(64));
    defer gpa.free(raw);
    try std.testing.expectEqualStrings("payload", raw);

    try tmp.dir.deleteFile(io, "a.txt");
    try tmp.dir.createDirPath(io, "sub/inner");
    try tmp.dir.deleteTree(io, "sub");
}
```

常用目录方法速查：

| 操作 | Zig 0.17 API |
| --- | --- |
| 创建单层 / 递归目录 | `dir.createDir(io, p, .default_dir)` / `dir.createDirPath(io, p)` |
| 删除文件 / 空目录 / 整棵目录树 | `dir.deleteFile(io, p)` / `dir.deleteDir(io, p)` / `dir.deleteTree(io, p)` |
| 移动/重命名 / 复制 | `dir.rename(old, dst_dir, new, io)` / `dir.copyFile(src, dst_dir, dst, io, .{})` |
| 单层遍历 / 递归遍历 | `dir.iterate()` / `dir.walk(gpa)`（需 `.iterate = true`） |

> `entry.kind` 在某些文件系统上可能是 `.unknown`，关键逻辑请用 `statFile` 复核；自己 `openDir` / `openFile` 拿到的句柄都要 `defer close(io)`，但 **`Io.Dir.cwd()` 不要 `close`**。

## 3. 原子写入：别让半截文件污染数据

直接覆盖写配置或状态文件，写到一半崩溃就会留下半截坏文件。正确做法是先写临时文件，再**原子替换**目标路径：

```zig
fn writeAtomic(dir: Io.Dir, io: Io, file_path: []const u8, data: []const u8) !void {
    var af = try dir.createFileAtomic(io, file_path, .{
        .replace = true,   // 目标已存在时允许替换
        .make_path = true, // 自动创建父目录
    });
    defer af.deinit(io); // 即使中途失败也会清理临时文件

    try af.file.writeStreamingAll(io, data);
    // 若还要断电耐久，replace 前先 try af.file.sync(io);
    try af.replace(io); // 原子把临时文件换上目标路径
}

test "atomic write replaces existing file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeAtomic(tmp.dir, io, "config.json", "{\"port\":8080}");
    try writeAtomic(tmp.dir, io, "config.json", "{\"port\":9090}");

    const raw = try tmp.dir.readFileAlloc(io, "config.json", gpa, .limited(1024));
    defer gpa.free(raw);
    try std.testing.expectEqualStrings("{\"port\":9090}", raw);
}
```

> ⚠️ **原子可见性 ≠ 断电耐久**：要断电不丢，`replace` 前需先 `af.file.sync(io)`，且 `replace` 后还要同步父目录（`std.Io` 目前未直接暴露 `Dir.sync`）。另外替换的是一个**新文件**，旧文件的权限位、属主、xattr 不会自动继承，符号链接也会被替换本身。

## 4. 踩坑预警

1. **遍历忘加 `.iterate = true`**：直接 `iterate()` / `walk()` 是 illegal behavior（安全模式可能 panic），不是可 `catch` 的错误。
2. **缓存 `entry.name` / `entry.path`**：指向迭代器内部缓冲，下一轮就会被覆盖；必须 `gpa.dupe`。
3. **遍历时删改条目**：结果未定义，先把目标路径收集起来，循环结束后再统一删除或重命名。
4. **`readFileAlloc` 不设上限**：务必用 `.limited(N)` 显式封顶。
5. **`createFileAtomic` 的 `.replace` 不一致**：想覆盖目标就必须 `.replace = true`；只想“不存在时创建”用 `af.link(io)` 并保持 `.replace = false`。
6. **防目录穿越只靠 `resolveAlloc`**：它不解析符号链接；安全场景要结合 `OpenFileOptions.resolve_beneath = true`（OS 支持时生效）与显式路径段校验。
