# AGENTS.md

面向协作开发者与 Agent 的简短规范。

## 项目约定

- **内容格式**：`src/content/docs/**/*.md` 使用普通 Markdown + YAML（`title`、`description`）。不要引入 MDX、私有标题语法、手写 HTML 锚点，也不要在正文中写死 `/znotes/` 或 `/znotes/preview/` 前缀（构建插件会自动按 `site.config.json` 的 `base` 重写）。
- **单一数据源**：站点 URL、`base`、Zig 版本、示例引用统一在 `site.config.json`；文章列表、任务分组、侧栏与示例映射统一在 `src/catalog.mjs`。
- **示例原则**：文档中的宣称必须有真实代码或测试支撑；单文件示例放 `examples/src/` 并登记进 `examples/build.zig`，独立构建示例放 `examples/build_zig_demo/`。
- **保留旧链接**：已发布文章尽量不删除旧 URL；拆篇时保留可读概览页及 `src/legacy-anchors.json` 中的显式锚点 ID。

## 改动后校验

- 配置与内容：`npm run check:config`
- 构建与内链/锚点检查：`npm run build`
- 浏览器回归（CI 自动运行）：`npm run check:browser`
- 示例测试：`examples/` 下 `zig build test --summary all`，`examples/build_zig_demo/` 下 `zig build check test run --summary all -- hello`

## 不要随意改动

- 不要移动或删除 `zine-baseline` 标签。
- 不要在未经确认的情况下升级 `package-lock.json` 中锁定的核心框架版本。
- 不要在 `deploy.yml` 中给 `build` 作业授予 `pages: write` / `id-token: write` 部署权限。
