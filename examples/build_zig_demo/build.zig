const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // 1) 强类型编译期选项，自动出现在 `zig build --help` 中
    const app_name = b.option([]const u8, "name", "App name") orelse "zdemo";
    const opts = b.addOptions();
    opts.addOption([]const u8, "app_name", app_name);

    // 2) 内部子模块：供库模块、可执行文件和测试步复用
    const math_mod = b.createModule(.{
        .root_source_file = b.path("src/math.zig"),
        .target = target,
        .optimize = optimize,
    });

    // 3) 命名库模块：外部依赖本包时可通过 dep.module("my_app") 获取
    const lib_mod = b.addModule("my_app", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "math", .module = math_mod },
        },
    });

    // 4) 主程序模块：挂载内部模块、编译期选项与 C 源文件
    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "my_app", .module = lib_mod },
            .{ .name = "math", .module = math_mod },
            .{ .name = "config", .module = opts.createModule() },
        },
    });
    // C 源码优化等级跟随 exe_mod.optimize，不手写 -O2
    exe_mod.addCSourceFile(.{
        .file = b.path("csrc/helper.c"),
        .flags = &.{ "-std=c11", "-Wall" },
    });

    const exe = b.addExecutable(.{
        .name = "zdemo",
        .root_module = exe_mod,
    });
    b.installArtifact(exe);

    // 5) zig build run -- hello
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs(); // 透传 `--` 后面的参数
    b.step("run", "Run app").dependOn(&run_cmd.step);

    // 6) zig build test：分别为子模块、库模块、主模块建测试
    const test_step = b.step("test", "Run all tests");
    for ([_]*std.Build.Module{ math_mod, lib_mod, exe_mod }) |m| {
        const t = b.addTest(.{ .root_module = m });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }

    // 7) zig build check：CI 格式检查
    const fmt = b.addFmt(.{
        .paths = &.{ b.path("src"), b.path("build.zig") },
        .check = true,
    });
    b.step("check", "Check formatting").dependOn(&fmt.step);
}
