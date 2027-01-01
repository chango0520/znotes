# ZNotes

面向有编程基础的中文开发者的 Zig 实战开发手册，基于 **Astro + Starlight** 构建，当前覆盖 **Zig 0.17.1**。

- 在线阅读：https://chango0520.github.io/znotes/
- Markdown 索引：https://chango0520.github.io/znotes/llms.txt
- 可运行示例：`examples/`（每次 push / PR 在 GitHub Actions 全量测试）

## 目录结构

```text
.
├── astro.config.mjs         # Astro + Starlight 配置（Pagefind、Expressive Code、rehype 插件）
├── site.config.json         # 单一站点配置（site、base、repo、examplesRef、zigVersion）
├── src/
│   ├── catalog.mjs          # 全站文章目录、任务分组、侧栏导航与示例映射
│   ├── content.config.ts    # Starlight 内容集合配置
│   ├── legacy-anchors.json  # 迁移保留的旧章节显式锚点 ID 映射
│   ├── markdown-plugins.mjs # 注入旧锚点 ID 与按 base 重写站内链接的 rehype 插件
│   ├── components/          # Brand、Home、Stack、Title 组件覆盖
│   ├── content/docs/        # 全部普通 Markdown 文章（无 MDX / 无私有标题语法）
│   └── styles/notes.css     # 主题、移动端单行顶栏、毛玻璃浮层与排版样式
├── static/
│   ├── mark.svg             # 品牌图标
│   ├── fonts/               # 本地 JetBrains Mono 字体
│   └── preview/index.html   # 旧 /preview/ 分享链接的无循环跳转页
├── scripts/
│   ├── check-config.mjs     # 校验目录一致性、示例路径、静态资源与锚点唯一性
│   ├── export.mjs           # 导出逐篇 .md、llms.txt 并校验产物 HTML/锚点/内链
│   ├── markdown-utils.mjs   # 围栏感知 Markdown 工具函数
│   └── verify.mjs           # Playwright 多视口（320–1440px）与交互/搜索回归校验
└── examples/                # 与文章一一对应的真实 Zig 示例与 build_zig_demo 工程
```

## 本地开发与校验

需要 Node.js 24（与 CI 一致）和 Zig 0.17.1。

```sh
# 1. 安装依赖并启动本地预览
npm ci
npm run dev

# 2. 校验配置、构建站点、导出 Markdown 并检查全部链接与锚点
npm run check:config
npm run build

# 3. 运行 Zig 示例测试
cd examples && zig build test --summary all
cd examples/build_zig_demo && zig build check test run --summary all -- hello
```

## 新增或修改文章

1. 在 `src/content/docs/<group>/<slug>.md` 新增普通 Markdown（只需要 `title` 与 `description` YAML 头，站内链接用相对站点根的 `/path/`）。
2. 在 `src/catalog.mjs` 的 `articles` 数组中登记一次（侧栏、工具栏、`llms.txt`、`.md` 导出和构建校验会自动读取）。
3. 若涉及新代码示例，先在 `examples/` 中编写并加入 `examples/build.zig`，确认 `zig test` 通过。
4. 推送前跑 `npm run check:config && npm run build`。

## 历史版本与回退

- 纯 Zine 迁移前快照保留在 Git 标签 `zine-baseline`（`97385d9`），切站前双站快照为 `6d0d369`。
- 迁移报告与 Phase 2–3 历史分支保存在 `migration/phase2`、`migration/phase3`。
