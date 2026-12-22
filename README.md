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
zine.ziggy                    # 站点配置（url_path_prefix = "znotes"）
.zine.ziggy-schema            # Zine 配置 schema（编辑器校验用）
content/
  index.smd                   # 首页（列出根目录下所有笔记卡片）
  syntax.smd                  # 《Zig 0.17.1 语法速查》
  # 以后按主题扩充时，可新增子目录（每个子目录需放一个 index.smd）：
  # stdlib/                   # 标准库笔记
  # projects/                 # 经典项目源码导读 / 实战
layouts/
  templates/base.shtml        # 公共骨架（顶栏 / 侧边栏 / 主题切换）
  home.shtml                  # 首页布局
  section.shtml               # 分区页布局（有子目录分组时使用）
  doc.shtml                   # 文档页布局（版本徽章 / 页内目录 / 上下篇 / Last updated）
assets/
  favicon.svg                 # 站点图标
  fonts/                      # 本地 JetBrains Mono 字体
  style.css                   # 浅色/深色双主题 + 语法高亮配色
  main.js                     # 主题切换、抽屉菜单、代码复制、目录高亮
.github/workflows/deploy.yml  # push 到 main 自动构建并部署 Pages
```

## 新增一篇笔记（或把 `.md` 改成 `.smd`）

1. 将文件后缀改为 `.smd`，放到 `content/` 下（或 `content/<分组>/` 下）。
2. 在文件开头加上 Ziggy frontmatter：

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

3. 调整标题与锚点：SuperMD 下建议正文主章节从 `#` 开始，并加 `$heading.id` 供目录跳转（配合 `zine.ziggy` 中的 `.headings_h2 = true`）：
   - `# [章节名]($heading.id("sec-id"))`
4. 检查代码块语言标签：必须是 Zine 认识的语言（`zig`、`sh`、`bash`、`console`、`ziggy`、`json` 等）；无高亮语言时留空，不要写 `text`。
5. 注意转义与链接：若原文里有裸写的 `$`，在正文中按 SuperMD 规则检查是否误触发指令；站内链接统一使用 `/znotes/...` 绝对路径。
6. push 到 `main`，等 GitHub Actions 部署完成。

## 备忘

- Zine 的 `zine_version` 必须和实际使用的版本一致。
- `url_path_prefix` 是 `znotes`，站内链接都是绝对路径 `/znotes/...`。
- 交互脚本用 `<script defer>` 加载，脚本里在 DOMContentLoaded 后才绑定按钮。
