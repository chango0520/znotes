import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { articles, findArticleBySlug, findSectionBySlug, zigVersion } from '../src/catalog.mjs';
import {
  extractCodeBlocks,
  extractHeadings,
  extractLinks,
  fileToSlug,
  headingPlainText,
  parseBlocks,
  parseFrontmatter,
  slugToRoute,
  splitLines,
  yamlString,
} from './markdown-utils.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const previewRoot = path.resolve(__dirname, '..');
const repoRoot = path.resolve(previewRoot, '..');
const contentDir = path.join(repoRoot, 'content');
const docsDir = path.join(previewRoot, 'src/content/docs');
const migrationDir = path.join(previewRoot, 'migration');
const anchorsOutPath = path.join(previewRoot, 'src/legacy-anchors.json');
const manifestOutPath = path.join(migrationDir, 'manifest.json');
const reportOutPath = path.join(migrationDir, 'report.md');

const PILOT_SLUGS = ['syntax', 'stdlib/allocators', 'projects/mini-pi-core'];

function walkSmd(dir, rel = '') {
  const results = [];
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const abs = path.join(dir, entry.name);
    const nextRel = rel ? `${rel}/${entry.name}` : entry.name;
    if (entry.isDirectory()) {
      results.push(...walkSmd(abs, nextRel));
    } else if (entry.name.endsWith('.smd')) {
      results.push({ abs, rel: nextRel.replace(/\\/g, '/') });
    }
  }
  return results.sort((a, b) => a.rel.localeCompare(b.rel));
}

function getSourceSha() {
  try {
    return execFileSync('git', ['rev-parse', 'origin/main'], { cwd: repoRoot, encoding: 'utf8' }).trim();
  } catch {
    try {
      return execFileSync('git', ['rev-parse', 'HEAD'], { cwd: repoRoot, encoding: 'utf8' }).trim();
    } catch {
      return 'unknown';
    }
  }
}

/**
 * Decode a double-quoted Ziggy string literal safely.
 */
function parseZiggyString(raw) {
  let out = '';
  for (let i = 0; i < raw.length; i++) {
    const ch = raw[i];
    if (ch !== '\\') {
      out += ch;
      continue;
    }
    i++;
    const esc = raw[i];
    if (esc === 'n') out += '\n';
    else if (esc === 'r') out += '\r';
    else if (esc === 't') out += '\t';
    else if (esc === '\\') out += '\\';
    else if (esc === '"') out += '"';
    else if (esc === 'u' && raw[i + 1] === '{') {
      const end = raw.indexOf('}', i + 2);
      const code = Number.parseInt(raw.slice(i + 2, end), 16);
      out += String.fromCodePoint(code);
      i = end;
    } else {
      throw new Error(`Unsupported Ziggy escape \\${esc} in "${raw}"`);
    }
  }
  return out;
}

function parseZiggyFrontmatter(text) {
  const normalized = text.replace(/\r\n/g, '\n').replace(/\r/g, '\n');
  const m = normalized.match(/^---\n([\s\S]*?)\n---\n([\s\S]*)$/);
  if (!m) throw new Error('Missing Ziggy frontmatter delimiter ---');
  const fm = m[1];
  const body = m[2];
  const grabString = (key) => {
    const re = new RegExp(`\\.${key}\\s*=\\s*"((?:\\\\.|[^"\\\\])*)"`);
    const match = fm.match(re);
    return match ? parseZiggyString(match[1]) : undefined;
  };
  const dateMatch = fm.match(/\.date\s*=\s*\.date\("([^"]+)"\)/);
  const updatedMatch = fm.match(/\.updated\s*=\s*"([^"]+)"/);
  const data = {
    title: grabString('title') ?? '',
    description: grabString('description') ?? '',
    date: dateMatch ? dateMatch[1] : undefined,
    updated: updatedMatch ? updatedMatch[1] : undefined,
    layout: grabString('layout') ?? '',
  };
  return { data, body };
}

/**
 * Convert a single SuperMD body to clean plain Markdown (NO HTML anchors, NO private heading syntax,
 * NO hardcoded /znotes/preview/ prefixes). Preserves all fenced code blocks byte-for-byte (LF).
 */
function convertBody(body) {
  const blocks = parseBlocks(body);
  const outLines = [];
  const headings = [];
  const headingOccurrences = new Map();

  for (const block of blocks) {
    if (block.kind === 'fence') {
      outLines.push(block.openingLine);
      if (block.content !== '' || block.endLine - block.startLine > 1) {
        outLines.push(block.content);
      }
      outLines.push(block.closingLine);
      continue;
    }

    const line = block.line;
    // Match any heading level with optional SuperMD explicit id: #{1,5} [Title]($heading.id("my-id"))
    const hm = line.match(/^(#{1,5})\s+(.*)$/);
    if (hm) {
      const newDepth = Math.min(6, hm[1].length + 1);
      const rawContent = hm[2].trim();
      const idMatch = rawContent.match(/^\[(.+)\]\(\$heading\.id\("([^"]+)"\)\)$/);
      const titleRaw = idMatch ? idMatch[1].trim() : rawContent;
      const id = idMatch ? idMatch[2].trim() : null;
      const plain = headingPlainText(titleRaw);
      const key = `${newDepth}:${plain}`;
      const occ = headingOccurrences.get(key) ?? 0;
      headingOccurrences.set(key, occ + 1);
      headings.push({
        depth: newDepth,
        id,
        raw: titleRaw,
        text: plain,
        occurrence: occ,
        line: block.lineNumber,
      });
      outLines.push(`${'#'.repeat(newDepth)} ${titleRaw}`);
      continue;
    }

    outLines.push(line);
  }

  return {
    markdown: outLines.join('\n').replace(/^\n+/, '').replace(/\n+$/, '\n'),
    headings,
  };
}

function buildSectionIndexMarkdown(slug, fmData, bodyConverted) {
  const secArticles = articles.filter((a) => a.section === slug);
  const lines = [
    '---',
    `title: ${yamlString(fmData.title)}`,
    `description: ${yamlString(fmData.description)}`,
    '---',
    '',
    bodyConverted.trim(),
    '',
    '## 目录',
    '',
    ...secArticles.map((a) => `- [${a.label}](/${a.slug}/)：${a.blurb}`),
    '',
  ];
  return lines.join('\n');
}

function buildArticleMarkdown(fmData, bodyConverted) {
  const lines = [
    '---',
    `title: ${yamlString(fmData.title)}`,
    `description: ${yamlString(fmData.description)}`,
    '---',
    '',
    bodyConverted.trim(),
    '',
  ];
  return lines.join('\n');
}

function docFilePath(slug) {
  if (!slug) return path.join(docsDir, 'index.md');
  if (findSectionBySlug(slug)) return path.join(docsDir, slug, 'index.md');
  return path.join(docsDir, `${slug}.md`);
}

function collectManifest() {
  const sourceSha = getSourceSha();
  const smdFiles = walkSmd(contentDir);
  const entries = [];
  const legacyAnchors = {};

  for (const file of smdFiles) {
    const raw = readFileSync(file.abs, 'utf8');
    const { data, body } = parseZiggyFrontmatter(raw);
    const slug = fileToSlug(file.rel);
    const route = slugToRoute(slug);
    const { markdown, headings } = convertBody(body);
    const codeBlocks = extractCodeBlocks(body).map(({ content, ...rest }) => rest);
    const links = extractLinks(markdown);
    const internalLinks = links.filter((l) => l.url.startsWith('/') && !l.url.startsWith('//'));
    const externalLinks = links.filter((l) => /^https?:\/\//.test(l.url));
    const article = findArticleBySlug(slug);
    const section = findSectionBySlug(slug);
    const isHome = slug === '';
    const targetPath = path.relative(previewRoot, docFilePath(slug)).replace(/\\/g, '/');
    const explicitAnchors = headings
      .filter((h) => h.id)
      .map((h) => ({ id: h.id, depth: h.depth, text: h.text, occurrence: h.occurrence }));

    // Check duplicate explicit IDs within the same page
    const seenIds = new Set();
    for (const a of explicitAnchors) {
      if (seenIds.has(a.id)) {
        throw new Error(`Duplicate legacy heading ID "#${a.id}" in ${file.rel}`);
      }
      seenIds.add(a.id);
    }

    if (explicitAnchors.length > 0 && !isHome) {
      legacyAnchors[slug] = explicitAnchors;
    }

    let status = 'pending';
    if (existsSync(docFilePath(slug))) {
      status = isHome ? 'custom-home' : 'migrated';
    }

    entries.push({
      sourceFile: `content/${file.rel}`,
      slug,
      kind: isHome ? 'home' : section ? 'section' : 'article',
      layout: data.layout,
      oldRoute: route,
      newRoute: route,
      targetFile: targetPath,
      title: data.title,
      description: data.description,
      legacyDate: data.date ?? null,
      updated: data.updated ?? null,
      example: article?.example ?? null,
      headingCount: headings.length,
      headings: headings.map((h) => ({ depth: h.depth, id: h.id, text: h.text, occurrence: h.occurrence })),
      explicitAnchors,
      codeBlockCount: codeBlocks.length,
      codeBlocks,
      internalLinks: internalLinks.map((l) => l.url),
      externalLinks: externalLinks.map((l) => l.url),
      status,
    });
  }

  return {
    sourceSha,
    generatedBy: 'preview/scripts/migrate.mjs',
    totalSourceFiles: entries.length,
    articleCount: entries.filter((e) => e.kind === 'article').length,
    sectionCount: entries.filter((e) => e.kind === 'section').length,
    totalCodeBlocks: entries.reduce((sum, e) => sum + e.codeBlockCount, 0),
    totalExplicitAnchors: entries.reduce((sum, e) => sum + e.explicitAnchors.length, 0),
    entries,
    legacyAnchors,
  };
}

function writeReport(manifest, parityResults = null) {
  const lines = [
    '# Phase 2 迁移清单与校验报告',
    '',
    `- 来源引用：\`${manifest.sourceSha}\``,
    `- 源文件总数：**${manifest.totalSourceFiles}**（${manifest.articleCount} 篇文章 + ${manifest.sectionCount} 个分区入口 + 1 首页）`,
    `- 代码块总数：**${manifest.totalCodeBlocks}**`,
    `- 显式锚点总数：**${manifest.totalExplicitAnchors}**`,
    `- 生成脚本：\`preview/scripts/migrate.mjs\``,
    '',
    '## 覆盖与差异总览',
    '',
    '| 类别 | 源文件 | 新文件 | 状态 | 代码块 | 显式锚点 | 站内链接 | 示例映射 |',
    '|---|---|---|---|---:|---:|---:|---|',
  ];

  for (const e of manifest.entries) {
    const ex = e.example ? `\`${e.example.path}\`` : '—';
    const check = parityResults?.get(e.slug);
    const statusLabel = check ? (check.ok ? '✅ 一致' : `❌ ${check.reason}`) : e.status;
    lines.push(
      `| ${e.kind} | \`${e.sourceFile}\` | \`${e.targetFile}\` | ${statusLabel} | ${e.codeBlockCount} | ${e.explicitAnchors.length} | ${e.internalLinks.length} | ${ex} |`
    );
  }

  lines.push('');
  lines.push('## 三篇试读样本核对');
  lines.push('');
  for (const slug of PILOT_SLUGS) {
    const e = manifest.entries.find((item) => item.slug === slug);
    const check = parityResults?.get(slug);
    lines.push(`- \`${slug}\`：${e.codeBlockCount} 个代码块，${e.explicitAnchors.length} 个显式锚点，${e.internalLinks.length} 条站内链接 — ${check ? (check.ok ? '通过' : `失败: ${check.reason}`) : '未核对'}`);
  }
  lines.push('');
  lines.push('## 备注');
  lines.push('');
  lines.push('- 首页 `preview/src/content/docs/index.md` 保留新版视觉与精选三卡，不以旧路线图覆盖，另在首页补全分区直达入口。');
  lines.push('- 普通文章为纯净 `.md` + YAML：无 `<div class="legacy-anchor"></div>`、无私有标题语法、无写死 `/znotes/preview/` 路径；显式锚点与子路径前缀由构建层 rehype 插件统一注入。');
  lines.push('- 历史 `.date` 仅保存在 `migration/manifest.json` 作排序参考，不冒充技术更新时间。');
  lines.push('');

  mkdirSync(migrationDir, { recursive: true });
  writeFileSync(reportOutPath, lines.join('\n'), 'utf8');
}

function checkConfigConsistency() {
  const zinePath = path.join(repoRoot, 'zine.ziggy');
  if (existsSync(zinePath)) {
    const zine = readFileSync(zinePath, 'utf8');
    const m = zine.match(/\.zig_version\s*=\s*"([^"]+)"/);
    if (m) {
      assert.equal(
        m[1],
        zigVersion,
        `site.config.json zigVersion (${zigVersion}) != zine.ziggy .zig_version (${m[1]})`
      );
    }
  }
}

function runConvert(force = false, onlySlugs = null) {
  const smdFiles = walkSmd(contentDir);
  let written = 0;
  let skipped = 0;
  for (const file of smdFiles) {
    const slug = fileToSlug(file.rel);
    if (slug === '') {
      skipped++;
      continue; // Keep custom Starlight splash homepage
    }
    if (onlySlugs && !onlySlugs.has(slug)) continue;
    const outPath = docFilePath(slug);
    if (existsSync(outPath) && !force) {
      skipped++;
      continue;
    }
    const raw = readFileSync(file.abs, 'utf8');
    const { data, body } = parseZiggyFrontmatter(raw);
    const { markdown } = convertBody(body);
    const output = findSectionBySlug(slug)
      ? buildSectionIndexMarkdown(slug, data, markdown)
      : buildArticleMarkdown(data, markdown);
    mkdirSync(path.dirname(outPath), { recursive: true });
    writeFileSync(outPath, output, 'utf8');
    written++;
  }
  console.log(`Converted ${written} files (skipped ${skipped}).`);
}

function runVerify(manifest) {
  checkConfigConsistency();
  const parityResults = new Map();
  const routeSet = new Set(manifest.entries.map((e) => e.slug));
  const anchorMap = new Map(manifest.entries.map((e) => [e.slug, new Set(e.explicitAnchors.map((a) => a.id))]));
  const errors = [];

  for (const entry of manifest.entries) {
    if (entry.kind === 'home') {
      parityResults.set(entry.slug, { ok: true, reason: '' });
      continue;
    }

    const outPath = docFilePath(entry.slug);
    if (!existsSync(outPath)) {
      const reason = `missing ${entry.targetFile}`;
      errors.push(`${entry.slug}: ${reason}`);
      parityResults.set(entry.slug, { ok: false, reason });
      continue;
    }

    const mdRaw = readFileSync(outPath, 'utf8');
    const { data, body } = parseFrontmatter(mdRaw);

    try {
      // 1. Frontmatter title & description match source
      assert.equal(data.title, entry.title, `title mismatch`);
      assert.equal(data.description, entry.description, `description mismatch`);

      // 2. No legacy HTML anchor divs, no SuperMD calls, no hardcoded /znotes/preview/ prefixes
      const proseLines = parseBlocks(body).filter((b) => b.kind === 'prose').map((b) => b.line);
      const proseJoined = proseLines.join('\n');
      assert(!proseJoined.includes('legacy-anchor'), 'found legacy-anchor HTML div');
      assert(!proseJoined.includes('$heading.id('), 'found unconverted $heading.id()');
      assert(!proseJoined.includes('/znotes/preview/'), 'found hardcoded /znotes/preview/ path');
      assert(!proseJoined.includes('](/znotes/'), 'found hardcoded /znotes/ link');

      // 3. Fenced code blocks match source order, language, and SHA-256 exactly
      const smdRaw = readFileSync(path.join(repoRoot, entry.sourceFile), 'utf8');
      const { body: smdBody } = parseZiggyFrontmatter(smdRaw);
      const srcBlocks = extractCodeBlocks(smdBody);
      const dstBlocks = extractCodeBlocks(body);
      assert.equal(dstBlocks.length, srcBlocks.length, `code block count ${dstBlocks.length} != ${srcBlocks.length}`);
      for (let i = 0; i < srcBlocks.length; i++) {
        assert.equal(dstBlocks[i].lang, srcBlocks[i].lang, `block #${i} lang mismatch`);
        assert.equal(dstBlocks[i].content, srcBlocks[i].content, `block #${i} content mismatch`);
      }

      // 4. Every explicit anchor heading exists in the converted Markdown
      const dstHeadings = extractHeadings(body);
      for (const anchor of entry.explicitAnchors) {
        const matches = dstHeadings.filter((h) => h.depth === anchor.depth && h.text === anchor.text);
        assert(matches[anchor.occurrence], `missing h${anchor.depth} for legacy anchor #${anchor.id} ("${anchor.text}")`);
      }

      // 5. All internal links resolve to a real migrated page and valid anchor (if fragment present)
      const dstLinks = extractLinks(body);
      for (const link of dstLinks) {
        if (link.url.startsWith('/') && !link.url.startsWith('//')) {
          const [pathname, hash] = link.url.split('#');
          const targetSlug = pathname.replace(/^\/+/, '').replace(/\/+$/, '');
          assert(routeSet.has(targetSlug), `broken internal link ${link.url} (unknown route)`);
          if (hash) {
            const validIds = anchorMap.get(targetSlug);
            assert(validIds?.has(hash), `broken internal anchor ${link.url} (not in legacy anchors of "${targetSlug}")`);
          }
        }
      }

      // 6. Example file/dir exists on disk
      if (entry.example) {
        assert(existsSync(path.join(repoRoot, entry.example.path)), `missing example path ${entry.example.path}`);
      }

      parityResults.set(entry.slug, { ok: true, reason: '' });
    } catch (err) {
      errors.push(`${entry.slug}: ${err.message}`);
      parityResults.set(entry.slug, { ok: false, reason: err.message });
    }
  }

  // Ensure every entry in catalog.mjs is covered and no orphan article exists in catalog
  const smdSlugs = new Set(manifest.entries.filter((e) => e.kind === 'article').map((e) => e.slug));
  for (const a of articles) {
    if (!smdSlugs.has(a.slug)) {
      errors.push(`catalog.mjs: unknown article slug "${a.slug}"`);
    }
  }
  for (const s of smdSlugs) {
    if (!findArticleBySlug(s)) {
      errors.push(`catalog.mjs: missing article slug "${s}"`);
    }
  }

  writeReport(manifest, parityResults);

  if (errors.length > 0) {
    console.error(`Migration verification failed (${errors.length} issue(s)):`);
    for (const err of errors) console.error('  -', err);
    process.exit(1);
  }

  console.log(
    `Migration parity OK: ${manifest.articleCount} articles, ${manifest.sectionCount} sections, ${manifest.totalCodeBlocks} code blocks, ${manifest.totalExplicitAnchors} legacy anchors.`
  );
}

const args = new Set(process.argv.slice(2));
const doManifest = args.has('--manifest');
const doConvert = args.has('--convert');
const doForce = args.has('--force');
const doSample = args.has('--sample');
const doVerify = args.has('--verify');

if (doConvert) {
  runConvert(doForce, doSample ? new Set(PILOT_SLUGS) : null);
}

const manifest = collectManifest();

if (doManifest || doConvert) {
  mkdirSync(migrationDir, { recursive: true });
  const { legacyAnchors, ...manifestOnly } = manifest;
  writeFileSync(manifestOutPath, JSON.stringify(manifestOnly, null, 2) + '\n', 'utf8');
  writeFileSync(anchorsOutPath, JSON.stringify(legacyAnchors, null, 2) + '\n', 'utf8');
  if (!doVerify) writeReport(manifest);
  console.log(
    `Wrote manifest (${manifest.totalSourceFiles} files, ${manifest.totalCodeBlocks} code blocks, ${manifest.totalExplicitAnchors} anchors) and src/legacy-anchors.json.`
  );
}

if (doVerify) {
  runVerify(manifest);
}

if (!doManifest && !doConvert && !doVerify) {
  console.log('Usage: node scripts/migrate.mjs [--manifest] [--convert [--sample] [--force]] [--verify]');
}
