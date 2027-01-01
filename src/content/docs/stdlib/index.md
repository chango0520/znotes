---
title: "标准库实战"
description: "按学习顺序拆解 Zig 标准库：错误与日志、分配器、std.Io、容器、std.mem、std.fmt、std.json、文件系统、配置管理、std.process、std.Io.net、std.http.Client、测试、并发与经典数据结构。"
---

别去硬背 `zig std` 里几百个模块了，日常写业务 80% 就围着下面这几块转。

每篇都遵循同一个套路：**先讲清设计原理（为什么这么设计）→ 再给能直接跑的新版范式 → 最后踩坑预警**。

## 目录

- [错误处理与日志](/stdlib/errors-logging/)：错误联合、defer/errdefer 与 std.log 分级输出。
- [分配器实战](/stdlib/allocators/)：比较分配策略，找到适合这批数据的生命周期。
- [std.Io 与缓冲流](/stdlib/io/)：stdout 缓冲、内存流与文件读写。
- [常用集合容器](/stdlib/containers/)：ArrayList、HashMap 与 ArrayHashMap 的非托管写法。
- [std.mem 与字符串](/stdlib/mem/)：切片查找、分割、拼接与 ASCII 字节操作。
- [std.fmt 格式化](/stdlib/fmt/)：数值解析、格式说明符与自定义 Formatter。
- [std.json 序列化](/stdlib/json/)：结构体映射、动态 Value 与流式序列化。
- [文件系统与原子写入](/stdlib/fs/)：Io.Dir 遍历、路径操作与安全原子替换。
- [配置管理实战](/stdlib/config/)：默认值、JSON 与环境变量分层合并。
- [std.process 子进程](/stdlib/process/)：命令行参数、环境变量与子进程管道。
- [std.Io.net 网络](/stdlib/net/)：TCP 流、UDP 数据报与地址解析。
- [std.http.Client](/stdlib/http-client/)：发请求、读响应与 POST 数据提交。
- [测试进阶](/stdlib/testing/)：表驱动、临时目录、内存流与分配失败注入。
- [并发与线程池](/stdlib/concurrency/)：线程、锁、条件变量与有界线程池。
- [LRU 与任务队列](/stdlib/data-structures/)：LRU Cache 与线程安全有界任务队列。
