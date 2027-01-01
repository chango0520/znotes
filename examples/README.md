# examples/

每篇笔记的代码在这里都有一个**真实可编译、可测试**的对应文件，
让「已通过 `zig test` 验证」从口号变成可复现的事实。
CI（`.github/workflows/ci.yml`）会在每次 push / PR 时全量跑一遍。

## 怎么跑

需要 Zig 0.17.1（与站点版本徽章一致，见 `zine.ziggy` 的 `.custom.zig_version`）。

```sh
cd examples
zig build test --summary all   # 全部示例
zig test src/containers.zig    # 单个示例
```

## 对照表

| 示例文件 | 对应笔记 | 状态 |
|---|---|---|
| `src/errors_logging.zig` | `content/stdlib/errors-logging.smd` | ✅ |
| `src/allocators.zig` | `content/stdlib/allocators.smd` | ✅ |
| `src/io.zig` | `content/stdlib/io.smd` | ✅ |
| `src/containers.zig` | `content/stdlib/containers.smd` | ✅ |
| `src/mem.zig` | `content/stdlib/mem.smd` | ✅ |
| `src/fmt.zig` | `content/stdlib/fmt.smd` | ✅ |
| `src/json.zig` | `content/stdlib/json.smd` | ✅ |
| `src/fs.zig` | `content/stdlib/fs.smd` | ✅ |
| `src/config.zig` | `content/stdlib/config.smd` | ✅ |
| `src/process.zig` | `content/stdlib/process.smd` | ⏳ 待 CI 验证 |
| `src/net.zig` | `content/stdlib/net.smd` | ⏳ 待 CI 验证 |
| `src/http_client.zig` | `content/stdlib/http-client.smd` | ⏳ 待 CI 验证 |
| `src/testing.zig` | `content/stdlib/testing.smd` | ✅ |
| `src/concurrency.zig` | `content/stdlib/concurrency.smd` | ✅ |
| `src/data_structures.zig` | `content/stdlib/data-structures.smd` | ✅ |
| `src/comptime.zig` | `content/advanced/comptime.smd` | ✅ |
| `src/binary_layout.zig` | `content/advanced/binary-layout.smd` | ✅ |
| `src/io_concurrency.zig` | `content/advanced/std-io-concurrency.smd` | ✅ |
| `build_zig_demo/` | `content/advanced/build-zig.smd` | ✅（`zig build check test run`） |
| `src/minigrep.zig` | `content/projects/minigrep.smd` | ✅ |
| `src/tcp_echo.zig` | `content/projects/tcp-echo.smd` | ✅（原文缺 main，补了胶水并标注） |
| `src/http_server.zig` | `content/projects/http-server.smd` | ✅ |
| `src/http_server_prod.zig` | `content/projects/http-server-prod.smd` | ✅ |
| `src/mini_pi.zig` | `content/projects/mini-pi-*.smd`（三篇） | ✅ |
| `src/zine_patterns.zig` | `content/reading/zine.smd` | ✅ |
| `src/syntax.zig` | `content/syntax.smd` | ✅（收录可独立验证的速查片段） |

## 约定

- 示例忠实于文章代码：只做组装（补默认上下文、去重复 import、
  分文件合并、main 改 test），不发明新功能。
- 文章代码有 bug 时，示例里做最小修复并用 `【示例修复】` 注释标明，
  同时回头修文章，不要让两者长期脱节。
- 文章正文表述与事实不符之处，先记在对应示例文件头注释里，修文时一并处理。
- 新增笔记：先在这里写出能跑的示例并加进 `build.zig` 的列表，再写文章。
