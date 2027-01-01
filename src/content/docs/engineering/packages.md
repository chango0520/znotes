---
title: "Zig 包管理：build.zig.zon 与依赖挂载"
description: "用 zig fetch 拉取依赖、读懂 build.zig.zon 的 fingerprint/paths/lazy 字段，以及在 build.zig 里安全挂载普通依赖与懒依赖。"
---

构建图心智模型、项目骨架与完整模板见 [build.zig 专题](/advanced/build-zig/)。本篇专门讲清楚外部 Zig 包的拉取、本地联调、发布打包清单与懒加载边界。

## 1. 命令行拉取（自动计算哈希）

```sh
# 1) 拉取 Git 仓库指定分支/标签/提交，并写入 build.zig.zon
zig fetch --save git+https://github.com/user/repo.git#v1.0.0

# 2) 拉取 Release 压缩包
zig fetch --save https://github.com/user/repo/archive/refs/tags/v1.0.0.tar.gz

```

> **本地兄弟目录联调不要用 `zig fetch --save ../my-local-lib`**：`fetch --save` 是把包按 url+hash 记录成快照，本地目录改了不会实时生效。联调应手写 `build.zig.zon` 里的 `.path` 依赖（见下），改完立刻生效；等联调完要发版时，再换成 url+hash 形式。

## 2. 读懂 `build.zig.zon`

```zig
.{
    .name = .my_app,          // 枚举字面量，不是字符串
    .version = "0.1.0",
    .fingerprint = 0x1234567890abcdef, // zig 首次构建会提示你填入
    .minimum_zig_version = "0.17.1",
    .dependencies = .{
        .foo = .{
            .url = "git+https://github.com/user/foo.git#v1.0.0",
            .hash = "...",
        },
        // 本地兄弟目录联调：手写 .path（无 url/hash），改动实时生效
        .my_local_lib = .{ .path = "../my-local-lib" },
        // 只有某平台/选项才用到的依赖可以懒加载
        .win_only = .{
            .url = "...",
            .hash = "...",
            .lazy = true,
        },
    },
    // 别人 fetch 你这个库时只会打包这些文件，漏写会导致对方编译失败！
    .paths = .{
        "build.zig",
        "build.zig.zon",
        "src",
        "csrc", // 模板里编了 csrc/helper.c，漏写它别人 fetch 后就缺文件
    },
}
```

## 3. 在 `build.zig` 中挂载依赖

```zig
const foo_dep = b.dependency("foo", .{
    .target = target,
    .optimize = optimize,
});
exe_mod.addImport("foo", foo_dep.module("foo"));

// 懒加载依赖：没用到时 zig 不会下载它（0.17 起推荐 dependencyLazy，替代旧名 lazyDependency）
if (target.result.os.tag == .windows) {
    if (b.dependencyLazy("win_only", .{
        .target = target,
        .optimize = optimize,
    })) |win_dep| {
        exe_mod.addImport("win_only", win_dep.module("win_only"));
    }
}
```

> **`dependencyLazy` 返回 `null` 不是错误**，表示这个懒依赖当前没被启用/没下载，上面代码就静默跳过了 `addImport`。但如果源码里无条件写了 `@import("win_only")`，后面会以「找不到模块」之类更难懂的方式失败，功能也可能被悄悄关掉。正确做法二选一：要么在 `null` 时明确 `@panic`/报错说明缺依赖，要么用构建选项（如 `b.option(bool, "enable_win", ...)`）显式控制功能开关，让「没挂载」和「代码不引用」始终一致。

## 4. 踩坑清单

1. **`.paths` 漏文件**：自己本地跑得好好的，别人一 `zig fetch` 就缺文件报错。尤其是 C 源码目录（`csrc/`）和额外资源，发版前记得核对 `.paths`。
2. **用 `zig fetch --save` 指向本地开发库**：本地快照不会跟随源码改动更新；开发期用 `.path = "../..."`。
3. **交叉编译依赖目标平台选项**：调用 `b.dependency("foo", .{ .target = target, .optimize = optimize })` 时记得透传 `target` 和 `optimize`。

## 延伸阅读

- [build.zig 专题](/advanced/build-zig/)：DAG 心智模型、项目骨架与通用模板。
- [C 互操作与 translate-c](/systems/c-interop/)：引入 `.c` 源码、系统库与头文件翻译。
