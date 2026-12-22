# ZNotes

Zig 学习笔记，用 [Zine](https://zine-ssg.io/) 构建，托管在 GitHub Pages：

**https://chango0520.github.io/znotes/**

## 本地开发

需要 [Zine](https://zine-ssg.io/) v0.14.1（单二进制，`zine_version` 已写在 `zine.ziggy` 里）。

```sh
zine          # 启动开发服务器 http://localhost:1990/znotes/
zine release  # 构建到 public/
```

## 目录结构

```
zine.ziggy              # 站点配置（url_path_prefix = "znotes"）
content/
  index.smd             # 首页（列出根目录下所有笔记卡片）
  syntax.smd            # 《Zig 0.17.1 语法速查》
layouts/
  templates/base.shtml  # 公共骨架（顶栏 / 侧边栏 / 主题切换）
  home.shtml            # 首页布局
  section.shtml         # 分区页布局（可选，以后有目录分组时用）
  doc.shtml             # 文档页布局（版本徽章 / 页内目录 / 上下篇 / Last updated）
assets/
  style.css             # 浅色/深色双主题 + 语法高亮配色
  main.js               # 主题切换、抽屉菜单、代码复制、目录高亮
.github/workflows/deploy.yml  # push 到 main 自动构建并部署 Pages
```

## 新增一篇笔记

1. 在 `content/` 下（或以后在 `content/<分组>/` 下）新建 `.smd` 文件，开头必须带 Ziggy frontmatter：

   ```
   ---
   .title = "标题",
   .description = "一句话简介（显示在列表卡片里）",
   .date = .date("2026-12-22T16:12:00"),
   .layout = "doc.shtml",
   .custom = .{
       .zig_version = "0.17.1",
   },
   ---
   ```

   - `.date` 同时决定侧边栏/上一篇下一篇排序和文末 `Last updated`，改文章时把它改成最新时间即可。
   - `.custom.zig_version` 会显示在标题旁边的版本徽章里（不写就不显示）。

2. 正文标题从 `#` 开始（SuperMD 要求），需要目录锚点时写
   `# [章节名]($heading.id("sec-id"))`，目录会自动生成。
3. 代码块语言名必须是 Zine 认识的语言（`zig`、`sh`、`bash`、`console`、`ziggy`、`json` 等；没有语言时留空，不要写 `text`）。
4. push 到 `main`，等 GitHub Actions 部署完成。

## 备忘

- Zine 的 `zine_version` 必须和实际使用的版本一致。
- `url_path_prefix` 是 `znotes`，站内链接都是绝对路径 `/znotes/...`。
- 笔记原文保留在手机工作区 `/workspace/zig-0.17.1-syntax.md`。
- 交互脚本用 `<script defer>` 加载，脚本里在 DOMContentLoaded 后才绑定按钮。
