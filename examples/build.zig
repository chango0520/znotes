const std = @import("std");

// 每篇笔记对应一个自包含的示例文件，`zig build test` 全部跑一遍。
// 新增笔记时：在 src/ 下加文件，并把文件名加进下面的列表。
const example_files = [_][]const u8{
    "src/syntax.zig",
    "src/errors_logging.zig",
    "src/allocators.zig",
    "src/io.zig",
    "src/containers.zig",
    "src/mem.zig",
    "src/fmt.zig",
    "src/json.zig",
    "src/fs.zig",
    "src/config.zig",
    "src/process.zig",
    "src/net.zig",
    "src/http_client.zig",
    "src/testing.zig",
    "src/concurrency.zig",
    "src/data_structures.zig",
    "src/comptime.zig",
    "src/minigrep.zig",
    "src/tcp_echo.zig",
    "src/http_server.zig",
    "src/http_server_prod.zig",
    "src/mini_pi.zig",
    "src/binary_layout.zig",
    "src/io_concurrency.zig",
    "src/zine_patterns.zig",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const test_step = b.step("test", "Run all example tests");

    for (example_files) |file| {
        const tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(file),
                .target = target,
                .optimize = optimize,
            }),
        });
        const run_tests = b.addRunArtifact(tests);
        test_step.dependOn(&run_tests.step);
    }
}
