//! 对应文章: content/stdlib/fs.smd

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
        try paths.appendSlice(gpa, entry.path);
        try paths.append(gpa, ';');
    }
    const expected_nested = "nested" ++ path.sep_str ++ "a.txt;";
    try std.testing.expect(std.mem.find(u8, paths.items, expected_nested) != null);
    try std.testing.expect(std.mem.find(u8, paths.items, "b.txt;") != null);
}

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

fn writeAtomic(dir: Io.Dir, io: Io, file_path: []const u8, data: []const u8) !void {
    var af = try dir.createFileAtomic(io, file_path, .{
        .replace = true,
        .make_path = true,
    });
    defer af.deinit(io);

    try af.file.writeStreamingAll(io, data);
    try af.replace(io);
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

test "directory iteration" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "a" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "b" });

    var dir = try tmp.dir.openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);

    var it = dir.iterate();
    var count: usize = 0;
    while (try it.next(io)) |entry| {
        const kind = if (entry.kind == .unknown)
            (try dir.statFile(io, entry.name, .{})).kind
        else
            entry.kind;
        try std.testing.expectEqual(Io.File.Kind.file, kind);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), count);
}
