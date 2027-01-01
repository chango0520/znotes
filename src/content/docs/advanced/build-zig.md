---
title: "build.zig 专题：DAG 心智模型、项目骨架与模板"
description: "掌握 Zig 新版构建图模型、推荐目录结构与多模块模板；外部包管理与 C 互操作已拆分为独立专题。"
---

> 完整可运行工程见仓库 `examples/build_zig_demo/`（多模块 + 编译期选项 + C 混编）。其中外部依赖与 C 互操作章节已独立成篇：
>
> - **[Zig 包管理：build.zig.zon 与依赖挂载](/engineering/packages/)**
> - **[C 互操作：extern、混编 C 源码与 translate-c](/systems/c-interop/)**

## 1. 核心心智模型：它不是 Makefile，是一张 DAG

写 `build.zig` 前先想明白三件事，后面就不会懵：

1. **它是构建图（DAG）描述程序**：`pub fn build(b: *std.Build)` 在**配置期**跑一遍，往 `b` 里注册一堆 `Step`（编译、安装、运行、测试）和它们之间的依赖关系；真正编译是在**执行期**由构建系统并发调度。
2. **一等公民是 `Module`，不是文件**：Zig 新版构建系统里，代码、编译目标、优化等级、libc 开关、C 源文件、外部依赖，全都挂在 `*std.Build.Module` 上；`exe` / `lib` / `test` 只是消费这个 `Module` 的外壳。
3. **源码路径用 `b.path(...)`**：别拼字符串或假设当前工作目录，这样项目被别人作为依赖 `zig fetch` 进去时也不会炸。但**构建期生成的文件**（代码生成、`addWriteFiles` 的产物等）没有源码路径，要用对应 Step 产出的 `LazyPath`（如 `wf.getDirectory()`、`step.getOutput()`），别拿 `b.path` 去拼生成目录。

## 2. 推荐项目骨架

别一上来搞十几层目录，按这个最小可扩展骨架起步，中小项目用到上线都够：

```
my-app/
├── build.zig           # 构建图定义
├── build.zig.zon       # 包元数据与依赖清单（类似 Cargo.toml）
├── src/
│   ├── main.zig        # 可执行程序入口（只做 CLI/参数/胶水）
│   ├── root.zig        # 库入口（导出 pub API，方便别人复用和写集成测试）
│   └── math.zig        # 业务子模块
├── csrc/               # （可选）随项目一起编的 C 源码 / 头文件
│   └── helper.c
└── tests/              # （可选）端到端测试
```

**成熟做法**：把核心逻辑尽量放进 `root.zig`（模块化导出），`main.zig` 保持薄薄一层（解析参数、初始化 `io`/`gpa`、调核心库）。以后想同时提供 CLI + 静态库 + 基准测试，直接复用同一个 `Module` 就行。

## 3. 一份可直接抄的 `build.zig` 模板

这份模板一次覆盖：**标准选项、类型安全编译期配置、内部多模块、C 源码混编、参数透传、分模块测试**：

```zig
// build.zig
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // 1) 编译期选项：类似 C 的 -DAPP_NAME=...，但强类型且自动出现在 --help 里
    const app_name = b.option([]const u8, "name", "App name") orelse "zdemo";
    const opts = b.addOptions();
    opts.addOption([]const u8, "app_name", app_name);

    // 2) 内部子模块：可同时给 exe、lib 和外部依赖复用
    const math_mod = b.createModule(.{
        .root_source_file = b.path("src/math.zig"),
        .target = target,
        .optimize = optimize,
    });

    // 3) 库模块：root.zig 导出 pub API（内部可再 @import("math") 转导出），
    //    用 addModule 命名后，别人依赖本包时可 dep.module("my_app") 拿到
    const lib_mod = b.addModule("my_app", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "math", .module = math_mod },
        },
    });

    // 4) 主模块：挂内部模块 + 编译期选项 + C 源文件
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

    // 6) zig build test：分别测子模块、库模块和主模块
    const test_step = b.step("test", "Run all tests");
    for ([_]*std.Build.Module{ math_mod, lib_mod, exe_mod }) |m| {
        const t = b.addTest(.{ .root_module = m });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }
}
```

对应 `src/main.zig` 里直接 `@import` 模块名即可：

```zig
const std = @import("std");
const math = @import("math");
const config = @import("config");

extern fn c_add(a: c_int, b: c_int) c_int;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const v = math.double(c_add(2, 3));
    std.debug.print("app={s} v={d} argc={d}\n", .{ config.app_name, v, args.len });
}
```

> 运行时自定义选项：`zig build -Dname=znotes -Doptimize=fast run -- hello`。

## 4. 引入外部 Zig 包（`build.zig.zon`）

外部依赖管理已独立成篇，请前往：**[Zig 包管理：build.zig.zon 与依赖挂载](/engineering/packages/)**。

### 命令行拉取（自动计算哈希）

见 [Zig 包管理 → 1. 命令行拉取](/engineering/packages/)。

### 读懂 `build.zig.zon`

见 [Zig 包管理 → 2. 读懂 build.zig.zon](/engineering/packages/)。

### 在 `build.zig` 中挂载依赖

见 [Zig 包管理 → 3. 在 build.zig 中挂载依赖](/engineering/packages/)。

## 5. 引入 C 源码与 C 库（四种方案怎么选）

C 互操作与头文件翻译已独立成篇，请前往：**[C 互操作：extern、混编 C 源码与 translate-c](/systems/c-interop/)**。

### 混编 C 源码 + 系统库

见 [C 互操作 → 2. 混编 C 源码 + 系统库](/systems/c-interop/)。

### 用 `translate-c` 翻译头文件

见 [C 互操作 → 3. 用 translate-c 翻译头文件](/systems/c-interop/)。

## 6. 成熟开发者的日常工程技巧

1. **导出库而不只是 exe**：如果你写的是可复用组件，用 `b.addModule("my_lib", .{ ... })` 暴露命名模块（供别人 `dep.module("my_lib")`），同时配一个 `b.addLibrary(.{ .linkage = .static, .name = "my_lib", .root_module = ... })` 给 C/其他语言链接。
2. **交叉编译一条命令**：
   ```sh
   zig build -Dtarget=aarch64-linux-musl -Doptimize=small
   ```
   **纯 Zig 代码、或只带自带 C 源码**的项目，连 Docker 都不用就能打跨平台二进制。依赖目标系统库时需自备 sysroot，详见 [C 互操作](/systems/c-interop/)。
3. **开发期增量监听**：
   ```sh
   zig build -fincremental --watch
   ```
   配合编辑器保存即编，体验飞起（`x86_64-linux` 下支持最好）。
4. **给 CI 配好 `fmt` 和 `check` 步**：把 `b.addFmt(.{ .paths = &.{ b.path("src"), b.path("build.zig") }, .check = true })` 挂到 `check` step 里，CI 跑 `zig build check test --summary all` 一步到位。
5. **同时写多个目标别重复 `createModule`**：子模块对象（如 `math_mod`）建一次，挂到 `exe_mod`、`lib_mod` 和测试步上复用；但注意**所有引用方要保持一致的 `target` 和 `optimize`**。

## 7. 高频踩坑清单

1. **老教程里的 `b.args`**：现在优先用 `run_cmd.addPassthruArgs()` 透传 `zig build run -- ...` 参数。
2. **多个测试步结果看不清**：默认输出很克制，排查时加 `--summary all`（例如 `zig build test --summary all`）。
3. **别把重逻辑塞进 `build.zig` 的顶层执行流**：记住 `build.zig` 只是在**搭图**，文件拷贝、代码生成等耗时动作必须封装成 `Step`（如 `addWriteFiles` / `addSystemCommand`），这样才能享受缓存和并发。
4. **被 import 文件里的 `test` 不会自动跑**：`zig test` / `addTest` 只发现根模块文件里、以及被 `test` 块显式引用到的文件里的测试；常见修法是在根文件里加 `test { _ = @import("math.zig"); }`，或给每个模块单独建一个 `addTest`。
5. **包管理与 C 互操作踩坑**：`.paths` 漏文件与本地 `.path` 联调见 **[Zig 包管理](/engineering/packages/)**；`link_libc = true` 与交叉编译 sysroot 见 **[C 互操作](/systems/c-interop/)**。
