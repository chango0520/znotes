# examples/

每篇笔记的代码在这里都有一个**真实可编译、可测试**的对应文件，
让「已通过 `zig test` 验证」从口号变成可复现的事实。
CI（`.github/workflows/ci.yml`）会在每次 push / PR 时全量跑一遍。

## 怎么跑

需要 Zig 0.17.1（与站点版本徽章一致，见根目录 `site.config.json` 的 `zigVersion`）。

```sh
cd examples
zig build test --summary all   # 全部示例
zig test src/containers.zig    # 单个示例

# 独立多模块 + C 混编示例
cd build_zig_demo
zig build check test run --summary all -- hello
```

## 对照表

| 示例文件 | 对应笔记 | 状态 |
|---|---|---|
| `src/errors_logging.zig` | `src/content/docs/stdlib/errors-logging.md` | ✅ |
| `src/allocators.zig` | `src/content/docs/stdlib/allocators.md` | ✅ |
| `src/io.zig` | `src/content/docs/stdlib/io.md` | ✅ |
| `src/containers.zig` | `src/content/docs/stdlib/containers.md` | ✅ |
| `src/mem.zig` | `src/content/docs/stdlib/mem.md` | ✅ |
| `src/fmt.zig` | `src/content/docs/stdlib/fmt.md` | ✅ |
| `src/json.zig` | `src/content/docs/stdlib/json.md` | ✅ |
| `src/fs.zig` | `src/content/docs/stdlib/fs.md` | ✅ |
| `src/config.zig` | `src/content/docs/stdlib/config.md` | ✅ |
| `src/process.zig` | `src/content/docs/stdlib/process.md` | ✅ |
| `src/net.zig` | `src/content/docs/stdlib/net.md` | ✅ |
| `src/http_client.zig` | `src/content/docs/stdlib/http-client.md` | ✅ |
| `src/testing.zig` | `src/content/docs/stdlib/testing.md` | ✅ |
| `src/concurrency.zig` | `stdlib/concurrency.md`、`concurrency/thread-pool.md` | ✅ |
| `src/data_structures.zig` | `stdlib/data-structures.md`、`memory/lru-cache.md`、`concurrency/bounded-queue.md` | ✅ |
| `src/comptime.zig` | `src/content/docs/advanced/comptime.md` | ✅ |
| `src/binary_layout.zig` | `src/content/docs/advanced/binary-layout.md` | ✅ |
| `src/io_concurrency.zig` | `src/content/docs/advanced/std-io-concurrency.md` | ✅ |
| `build_zig_demo/` | `advanced/build-zig.md`、`engineering/packages.md`、`systems/c-interop.md` | ✅（`zig build check test run`） |
| `src/minigrep.zig` | `src/content/docs/projects/minigrep.md` | ✅ |
| `src/tcp_echo.zig` | `src/content/docs/projects/tcp-echo.md` | ✅（原文缺 main，补了胶水并标注） |
| `src/http_server.zig` | `src/content/docs/projects/http-server.md` | ✅ |
| `src/http_server_prod.zig` | `src/content/docs/projects/http-server-prod.md` | ✅ |
| `src/mini_pi.zig` | `src/content/docs/projects/mini-pi-*.md`（四篇） | ✅ |
| `src/zine_patterns.zig` | `src/content/docs/reading/zine.md` | ✅ |
| `src/syntax.zig` | `src/content/docs/syntax.md` | ✅（收录可独立验证的速查片段） |

## 约定

- 示例忠实于文章代码：只做组装（补默认上下文、去重复 import、分文件合并、main 改 test），不发明新功能。
- 文章代码有 bug 时，示例里做最小修复并用 `【示例修复】` 注释标明，同时回头修文章，不要让两者长期脱节。
- 新增笔记：先在这里写出能跑的示例并加进 `build.zig` 的列表，再写文章并登记到 `src/catalog.mjs`。
