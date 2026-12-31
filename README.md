# ZNotes

Zig 学习笔记，用 [Zine](https://zine-ssg.io/) 构建，托管在 GitHub Pages：

**https://chango0520.github.io/znotes/**

## 本地开发

需要 [Zine](https://zine-ssg.io/) v0.14.1（单二进制，`zine_version` 已写在 `zine.ziggy` 里）和 Zig 0.17.1（用于构建期生成全站搜索索引 `assets/search-index.json`，该文件已加入 `.gitignore`）。

```sh
zig run tools/gen_search_index.zig  # 生成 assets/search-index.json
zine                                # 启动开发服务器 http://localhost:1990/znotes/
zine release                        # 构建到 public/
```

## 目录结构

```
zine.ziggy                    # 站点配置（url_path_prefix = "znotes"）
.zine.ziggy-schema            # Zine 配置 schema（编辑器校验用）
content/
  index.smd                   # 首页（列出根目录下所有笔记卡片）
  syntax.smd                  # 《Zig 语法速查》
  # 按主题分组的子目录（每个子目录需放一个 index.smd）：
  stdlib/                     # 标准库实战
  advanced/                   # 工程化与进阶（build.zig / comptime）
  projects/                   # 项目实战（minigrep / tcp-echo / HTTP / Mini-Pi）
layouts/
  templates/base.shtml        # 公共骨架（顶栏 / 侧边栏 / 搜索弹层 / 主题切换）
  home.shtml                  # 首页布局（含动态生成的官方文档链接）
  section.shtml               # 分区页布局
  doc.shtml                   # 文档页布局（版本徽章 / 页内目录 / 上下篇 / Last updated）
assets/
  favicon.svg                 # 站点图标
  fonts/                      # 本地 JetBrains Mono 字体
  style.css                   # 浅色/深色双主题 + 语法高亮配色 + 搜索弹层样式
  main.js                     # 主题切换、抽屉菜单、代码复制、目录高亮、全站搜索
tools/
  gen_search_index.zig        # 构建期全站搜索索引生成器（输出 assets/search-index.json）
.github/workflows/deploy.yml  # push 到 main 自动生成索引、构建并部署 Pages
.github/workflows/ci.yml      # push/PR 时跑 examples 测试 + 搜索索引测试 + 站点构建检查
examples/                     # 每篇笔记的可编译示例（zig build test 全量验证，见 examples/README.md）
```

## 统一版本管理

全站默认 Zig 版本只在 [`zine.ziggy`](zine.ziggy) 的 `.custom.zig_version` 里维护**一份**：

```ziggy
.custom = .{
    .zig_version = "0.17.1",
},
```

- 升级 Zig 版本时，只需改这一处：首页/分区/文档标题旁的版本徽章、以及首页官方文档与标准库链接都会自动更新。
- 平时写文章**不要在标题、简介和正文里重复写死当前版本号**（只保留如 `#zig-0.17.x` 分支名、“Zig 0.17 起……”这类历史变更说明）。
- 如果以后某篇旧文章暂时没来得及迁到新版，只需在**那一篇**的 frontmatter 里加 `.custom = .{ .zig_version = "0.17.1" }` 单独覆盖即可。

## 新增一篇笔记（或把 `.md` 改成 `.smd`）

1. 将文件后缀改为 `.smd`，放到 `content/` 下（或 `content/<分组>/` 下）。
2. 在文件开头加上 Ziggy frontmatter：

   ```
   ---
   .title = "标题",
   .description = "一句话简介（显示在列表卡片里）",
   .date = .date("2026-12-22T16:12:00"),
   .layout = "doc.shtml",
   ---
   ```

   - `.date` 同时决定侧边栏/卡片排序和文末 `Last updated`（Zine 默认按 `.date` **倒序**排列，越新越靠前；`doc.shtml` 的上一篇/下一篇已对齐侧边栏阅读顺序）。
   - 默认继承 `zine.ziggy` 中的 `.custom.zig_version`；只有需要固定旧版本时才在单页覆盖。

3. 调整标题与锚点：SuperMD 下建议正文主章节从 `#` 开始，并加 `$heading.id` 供目录跳转（配合 `zine.ziggy` 中的 `.headings_h2 = true`）：
   - `# [章节名]($heading.id("sec-id"))`
4. 检查代码块语言标签：必须是 Zine 认识的语言（`zig`、`sh`、`bash`、`console`、`ziggy`、`json` 等）；无高亮语言时留空，不要写 `text`。
5. 注意转义与链接：若原文里有裸写的 `$`，在正文中按 SuperMD 规则检查是否误触发指令；站内链接写成 `/syntax/`、`/stdlib/io/` 这样的站内路径即可，SuperMD 会自动拼接 `url_path_prefix`（不要手动写 `/znotes`）。
6. push 到 `main`，等 GitHub Actions 部署完成。

## 备忘

- Zine 的 `zine_version` 必须和实际使用的版本一致。
- `url_path_prefix` 是 `znotes`，正文站内链接不要手动带 `/znotes` 前缀，SuperMD 会自动拼接。
- 交互脚本用 `<script defer>` 加载，脚本里在 DOMContentLoaded 后才绑定按钮。
