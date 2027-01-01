---
title: "数据结构实战：LRU Cache 与线程安全任务队列"
description: "本篇已拆分为 LRU Cache 与线程安全有界任务队列两篇独立专题，此处保留总览与原有章节锚点导航。"
---

> 本篇已按主题拆分为两篇独立文章，原链接与章节锚点均继续有效：
>
> - **[LRU Cache：HashMap + 双向链表](/memory/lru-cache/)**（内存与数据结构）
> - **[线程安全有界任务队列](/concurrency/bounded-queue/)**（并发与网络）

## 1. 为什么是这两个结构？

- **LRU Cache**：把「`HashMap` 的 O(1) 查找」和「双向链表的 O(1) 移动/删除」拼在一起，是缓存淘汰的经典解法；前置见 [常用集合容器](/stdlib/containers/)、[分配器实战](/stdlib/allocators/) 与 [comptime 与泛型](/advanced/comptime/)。
- **线程安全任务队列**：把 [并发原语](/stdlib/concurrency/) 的 `Io.Mutex` / `Io.Condition` 落成一个可复用的有界环形缓冲区，生产者满了能等、消费者空了能等、关闭后能把剩余元素排空。

## 2. LRU Cache：HashMap + 双向链表

完整实现、指针稳定性说明与所有权契约已移至：**[LRU Cache → 1. 核心不变式与实现](/memory/lru-cache/)**。

## 3. LRU 测试：命中会刷新顺序

命中刷新、淘汰顺序与零容量拒绝测试已移至：**[LRU Cache → 2. 测试：命中会刷新顺序](/memory/lru-cache/)**。

## 4. 线程安全有界任务队列

环形缓冲区设计与 `push` / `pop` / `close` 实现已移至：**[线程安全有界任务队列 → 1. 环形缓冲区与同步设计](/concurrency/bounded-queue/)**。

## 5. 生产者消费者测试

生产者消费者排空测试、取消与关闭语义区分及元素所有权说明已移至：**[线程安全有界任务队列 → 2. 生产者消费者测试](/concurrency/bounded-queue/)**。

## 6. 踩坑预警

两篇专题各自保留了对应的踩坑清单：

- **[LRU Cache 踩坑预警](/memory/lru-cache/)**：节点指针稳定性、更新已有 key、`AutoHashMap` 切片 key、容量为 0、K/V 所有权契约。
- **[有界任务队列踩坑预警](/concurrency/bounded-queue/)**：`while` 防虚假唤醒、优雅排空、`@compileError` 拒绝零容量、区分 `error.Canceled` 与 `error.QueueClosed`。
