# Phase 2 迁移清单与校验报告

- 来源引用：`128ce5f8860516d70839b867434f7104351e5e3f`
- 源文件总数：**34**（29 篇文章 + 4 个分区入口 + 1 首页）
- 代码块总数：**172**
- 显式锚点总数：**190**
- 生成脚本：`preview/scripts/migrate.mjs`

## 覆盖与差异总览

| 类别 | 源文件 | 新文件 | 状态 | 代码块 | 显式锚点 | 站内链接 | 示例映射 |
|---|---|---|---|---:|---:|---:|---|
| article | `content/advanced/binary-layout.smd` | `src/content/docs/advanced/binary-layout.md` | ✅ 一致 | 6 | 6 | 0 | `examples/src/binary_layout.zig` |
| article | `content/advanced/build-zig.smd` | `src/content/docs/advanced/build-zig.md` | ✅ 一致 | 11 | 12 | 0 | `examples/build_zig_demo` |
| article | `content/advanced/comptime.smd` | `src/content/docs/advanced/comptime.md` | ✅ 一致 | 4 | 7 | 1 | `examples/src/comptime.zig` |
| section | `content/advanced/index.smd` | `src/content/docs/advanced/index.md` | ✅ 一致 | 0 | 0 | 0 | — |
| article | `content/advanced/std-io-concurrency.smd` | `src/content/docs/advanced/std-io-concurrency.md` | ✅ 一致 | 5 | 6 | 3 | `examples/src/io_concurrency.zig` |
| home | `content/index.smd` | `src/content/docs/index.md` | ✅ 一致 | 0 | 1 | 1 | — |
| article | `content/projects/http-server-prod.smd` | `src/content/docs/projects/http-server-prod.md` | ✅ 一致 | 6 | 9 | 2 | `examples/src/http_server_prod.zig` |
| article | `content/projects/http-server.smd` | `src/content/docs/projects/http-server.md` | ✅ 一致 | 8 | 7 | 4 | `examples/src/http_server.zig` |
| section | `content/projects/index.smd` | `src/content/docs/projects/index.md` | ✅ 一致 | 0 | 0 | 0 | — |
| article | `content/projects/mini-pi-cli.smd` | `src/content/docs/projects/mini-pi-cli.md` | ✅ 一致 | 4 | 7 | 3 | `examples/src/mini_pi.zig` |
| article | `content/projects/mini-pi-core.smd` | `src/content/docs/projects/mini-pi-core.md` | ✅ 一致 | 8 | 7 | 3 | `examples/src/mini_pi.zig` |
| article | `content/projects/mini-pi-session.smd` | `src/content/docs/projects/mini-pi-session.md` | ✅ 一致 | 2 | 4 | 3 | `examples/src/mini_pi.zig` |
| article | `content/projects/mini-pi-sse.smd` | `src/content/docs/projects/mini-pi-sse.md` | ✅ 一致 | 5 | 5 | 1 | `examples/src/mini_pi.zig` |
| article | `content/projects/minigrep.smd` | `src/content/docs/projects/minigrep.md` | ✅ 一致 | 7 | 8 | 6 | `examples/src/minigrep.zig` |
| article | `content/projects/tcp-echo.smd` | `src/content/docs/projects/tcp-echo.md` | ✅ 一致 | 5 | 7 | 8 | `examples/src/tcp_echo.zig` |
| section | `content/reading/index.smd` | `src/content/docs/reading/index.md` | ✅ 一致 | 0 | 0 | 0 | — |
| article | `content/reading/zine.smd` | `src/content/docs/reading/zine.md` | ✅ 一致 | 4 | 5 | 1 | `examples/src/zine_patterns.zig` |
| article | `content/stdlib/allocators.smd` | `src/content/docs/stdlib/allocators.md` | ✅ 一致 | 5 | 5 | 1 | `examples/src/allocators.zig` |
| article | `content/stdlib/concurrency.smd` | `src/content/docs/stdlib/concurrency.md` | ✅ 一致 | 4 | 6 | 1 | `examples/src/concurrency.zig` |
| article | `content/stdlib/config.smd` | `src/content/docs/stdlib/config.md` | ✅ 一致 | 2 | 4 | 3 | `examples/src/config.zig` |
| article | `content/stdlib/containers.smd` | `src/content/docs/stdlib/containers.md` | ✅ 一致 | 6 | 5 | 4 | `examples/src/containers.zig` |
| article | `content/stdlib/data-structures.smd` | `src/content/docs/stdlib/data-structures.md` | ✅ 一致 | 4 | 6 | 1 | `examples/src/data_structures.zig` |
| article | `content/stdlib/errors-logging.smd` | `src/content/docs/stdlib/errors-logging.md` | ✅ 一致 | 6 | 6 | 0 | `examples/src/errors_logging.zig` |
| article | `content/stdlib/fmt.smd` | `src/content/docs/stdlib/fmt.md` | ✅ 一致 | 3 | 4 | 1 | `examples/src/fmt.zig` |
| article | `content/stdlib/fs.smd` | `src/content/docs/stdlib/fs.md` | ✅ 一致 | 4 | 5 | 0 | `examples/src/fs.zig` |
| article | `content/stdlib/http-client.smd` | `src/content/docs/stdlib/http-client.md` | ✅ 一致 | 4 | 5 | 1 | `examples/src/http_client.zig` |
| section | `content/stdlib/index.smd` | `src/content/docs/stdlib/index.md` | ✅ 一致 | 0 | 0 | 0 | — |
| article | `content/stdlib/io.smd` | `src/content/docs/stdlib/io.md` | ✅ 一致 | 3 | 5 | 1 | `examples/src/io.zig` |
| article | `content/stdlib/json.smd` | `src/content/docs/stdlib/json.md` | ✅ 一致 | 4 | 5 | 0 | `examples/src/json.zig` |
| article | `content/stdlib/mem.smd` | `src/content/docs/stdlib/mem.md` | ✅ 一致 | 5 | 6 | 2 | `examples/src/mem.zig` |
| article | `content/stdlib/net.smd` | `src/content/docs/stdlib/net.md` | ✅ 一致 | 2 | 5 | 3 | `examples/src/net.zig` |
| article | `content/stdlib/process.smd` | `src/content/docs/stdlib/process.md` | ✅ 一致 | 4 | 5 | 1 | `examples/src/process.zig` |
| article | `content/stdlib/testing.smd` | `src/content/docs/stdlib/testing.md` | ✅ 一致 | 8 | 7 | 0 | `examples/src/testing.zig` |
| article | `content/syntax.smd` | `src/content/docs/syntax.md` | ✅ 一致 | 33 | 20 | 4 | `examples/src/syntax.zig` |

## 三篇试读样本核对

- `syntax`：33 个代码块，20 个显式锚点，4 条站内链接 — 通过
- `stdlib/allocators`：5 个代码块，5 个显式锚点，1 条站内链接 — 通过
- `projects/mini-pi-core`：8 个代码块，7 个显式锚点，3 条站内链接 — 通过

## 备注

- 首页 `preview/src/content/docs/index.md` 保留新版视觉与精选三卡，不以旧路线图覆盖，另在首页补全分区直达入口。
- 普通文章为纯净 `.md` + YAML：无 `<div class="legacy-anchor"></div>`、无私有标题语法、无写死 `/znotes/preview/` 路径；显式锚点与子路径前缀由构建层 rehype 插件统一注入。
- 历史 `.date` 仅保存在 `migration/manifest.json` 作排序参考，不冒充技术更新时间。
