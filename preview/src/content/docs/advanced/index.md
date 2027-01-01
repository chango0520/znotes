---
title: "工程化与进阶"
description: "跳出单个标准库模块：搞定 build.zig 多模块/依赖/C 互操作、comptime 编译期编程、二进制协议与内存布局，以及 std.Io 结构化并发。"
---

标准库会用之后，写稍大一点的项目一定会撞上两道关：**怎么把工程搭得干净好扩展（构建系统、外部包、C 互操作）**，以及**怎么克制地用 `comptime` 消掉重复代码**。

这个分区专门收这类跨模块、偏向工程化与语言机制的专题，帮你顺畅从“写单个测试文件”过渡到“搭完整项目”。

## 目录

- [build.zig 专题](/advanced/build-zig/)：项目骨架、多模块、外部依赖与 C 互操作。
- [comptime 与泛型](/advanced/comptime/)：查表生成、泛型容器与结构体反射打印。
- [二进制协议与布局](/advanced/binary-layout/)：extern/packed struct、字节序与零拷贝解析。
- [std.Io 结构化并发](/advanced/std-io-concurrency/)：io.async、Io.Group、Io.Select 与取消模型。
