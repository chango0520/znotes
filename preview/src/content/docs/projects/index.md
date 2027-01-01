---
title: "项目实战"
description: "从 CLI、TCP、生产化 HTTP 服务器到 Mini-Pi Agent Harness 四篇收官，全部贯彻核心层零外部依赖直接可测。"
---

写 Zig 最容易踩的工程坑就是把解析参数、业务逻辑、文件/网络 I/O 全塞进 `main.zig`。结果改一行就得手敲命令测，根本没法写单元测试。

这个分区每篇都贯彻同一条解耦原则：**`main.zig` 只做薄胶水，核心逻辑依赖抽象接口（`*Io.Reader` / `*Io.Writer` / 纯数据），全部能用内存直接跑 `zig test`**。

## 目录

- [minigrep CLI](/projects/minigrep/)：命令行分层设计与可测试核心逻辑。
- [TCP Echo 服务](/projects/tcp-echo/)：协议层与传输层解耦的回声服务。
- [迷你 HTTP 服务器](/projects/http-server/)：请求解析、路由与协议层内存单测。
- [生产化 HTTP 服务器](/projects/http-server-prod/)：超时、背压、静态文件安全与优雅关闭。
- [Mini-Pi · 核心循环](/projects/mini-pi-core/)：跟着一条消息走完 Agent Loop，用 Mock 验证多轮调用。
- [Mini-Pi · SSE 与工具](/projects/mini-pi-sse/)：流式 HTTP/SSE 客户端与工具权限沙箱。
- [Mini-Pi · 会话持久化](/projects/mini-pi-session/)：JSONL 尾行容错与本地 SSE 端到端联调。
- [Mini-Pi · 交互式 CLI](/projects/mini-pi-cli/)：轻量 ANSI 渲染、确认器与双 Arena REPL。
