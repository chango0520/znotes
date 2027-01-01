---
title: "C 互操作：extern、混编 C 源码与 translate-c"
description: "在 Zig 0.17.1 中按场景选择 extern fn、addCSourceFiles、linkSystemLibrary 与外部 translate-c 包。"
---

构建图心智模型与多模块骨架见 [build.zig 专题](/advanced/build-zig/)；涉及外部包 `zig fetch` 与 `build.zig.zon` 时先看 [Zig 包管理](/engineering/packages/)。

## 1. 四种方案怎么选

| 场景 | 推荐方案 | 说明 |
|---|---|---|
| 只调一两个 libc 或 C 函数 | `extern fn` + `link_libc = true` | 零依赖、最轻最快 |
| 项目里自带少量 `.c` / `.h` | `addCSourceFile(s)` + `addIncludePath` | Zig 内置 clang，跨平台直接编，**连 gcc 都不用装** |
| 链接系统库（如 `libm`、`sqlite3`） | `linkSystemLibrary("sqlite3", .{})` | 需本机已装开发头与库；可加 `.use_pkg_config = .force` |
| 要完整解析复杂 `.h` 头文件 | 外部 **`translate-c`** 包 | 0.17 起已移除 `@cImport`，官方推荐改用外部包 |

## 2. 混编 C 源码 + 系统库

```zig
exe_mod.link_libc = true;
exe_mod.addIncludePath(b.path("csrc/include"));
exe_mod.addCSourceFiles(.{
    .root = b.path("csrc"),
    .files = &.{ "helper.c", "parser.c" },
    .flags = &.{ "-std=c11", "-Wall" },
});
exe_mod.linkSystemLibrary("m", .{});
```

> C 源码的优化等级由模块的 `optimize` 统一决定，**别再在 flags 里手写 `-O2`**：两者叠加时谁生效不直观，还会让 Debug 构建里的 C 代码失去调试信息。要调优化就改 `-Doptimize=...`。

## 3. 用 `translate-c` 翻译头文件

```sh
zig fetch --save git+https://codeberg.org/ziglang/translate-c#zig-0.17.x
```

```zig
const tc_dep = b.dependency("translate_c", .{});
const t: @import("translate_c").Translator = .init(tc_dep, .{
    .c_source_file = b.path("csrc/c.h"),
    .target = target,
    .optimize = optimize,
});
exe_mod.addImport("c", t.mod);
// 代码里直接：const c = @import("c");
```

注意 `translate-c` 只负责把头文件**声明**翻译成 Zig 代码，不等于把 C 库编进来了：

- 头文件 `#include` 了别的头时，要给 Translator 补 include 路径（`include_paths` 等选项），否则翻译期就找不到文件；
- 用到 libc 类型/函数时模块仍需 `link_libc = true`；
- 函数的**实现**还得自己链接：自带 `.c` 用 `addCSourceFile`，系统库用 `linkSystemLibrary`。只翻译一个自包含头文件能过，不代表真实项目不用补这三步。

## 4. 踩坑清单

1. **`link_libc = true` 忘加**：调了 `extern` 或 C 源码却报一堆 `undefined symbol`，先检查这一项。
2. **交叉编译依赖目标系统库**：纯 Zig 或仅带自带 C 源码的项目可以直接 `zig build -Dtarget=aarch64-linux-musl`；一旦用了 `linkSystemLibrary`，必须自备目标平台的头文件与库（sysroot 等）。
3. **打包别漏 `csrc/`**：如果库被别人通过 `zig fetch` 引用，务必在 `build.zig.zon` 的 `.paths` 里包含 `csrc/`。
