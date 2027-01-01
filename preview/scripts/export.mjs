import assert from 'node:assert/strict';
import { cpSync, existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  articles,
  base,
  isPreview,
  sectionPages,
  site,
  taskGroups,
  withBase,
  zigVersion,
} from '../src/catalog.mjs';
import { parseFrontmatter, rewriteMarkdownLinks } from './markdown-utils.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const previewRoot = path.resolve(__dirname, '..');
const docsDir = path.join(previewRoot, 'src/content/docs');
const distDir = path.join(previewRoot, 'dist');
const fontsSrcDir = path.resolve(previewRoot, '../assets/fonts');
const legacyAnchors = JSON.parse(readFileSync(path.join(previewRoot, 'src/legacy-anchors.json'), 'utf8'));

function toAbsoluteUrl(url) {
  if (!url.startsWith('/') || url.startsWith('//')) return url;
  return `${site}${withBase(url)}`;
}

function exportMarkdownAndIndex() {
  const indexLines = [
    `# ZNotes · Zig 中文开发手册${isPreview ? '（全量预览）' : ''}`,
    '',
    `> 基于 Zig ${zigVersion}，示例可复现、版本有依据。`,
    '',
  ];

  for (const group of taskGroups) {
    const items = articles.filter((a) => a.taskGroup === group.id);
    indexLines.push(`## ${group.label}`, '');
    for (const article of items) {
      const srcPath = path.join(docsDir, `${article.slug}.md`);
      const raw = readFileSync(srcPath, 'utf8');
      const { data, body } = parseFrontmatter(raw);
      assert(data.title, `Missing title in ${article.slug}.md`);

      const cleanBody = rewriteMarkdownLinks(body, (url) => toAbsoluteUrl(url)).trim();
      const exported = [`# ${data.title}`, '', cleanBody, ''].join('\n');

      const outPath = path.join(distDir, `${article.slug}.md`);
      mkdirSync(path.dirname(outPath), { recursive: true });
      writeFileSync(outPath, exported, 'utf8');

      // Keep compatibility overview pages accessible as .md, omit duplicates from llms.txt index.
      if (!article.isCompatOverview) {
        const prefix = article.subGroup === 'mini-pi' ? 'Mini-Pi ' : '';
        indexLines.push(`- [${prefix}${article.label}](${site}${withBase(`${article.slug}.md`)}): ${article.blurb}`);
      }
    }
    indexLines.push('');
  }

  writeFileSync(path.join(distDir, 'llms.txt'), indexLines.join('\n'), 'utf8');
  console.log(`Exported ${articles.length} Markdown files and llms.txt.`);
}

function extractHtmlIds(html) {
  const ids = [];
  const re = /\bid="([^"]+)"/g;
  let m;
  while ((m = re.exec(html)) !== null) {
    ids.push(m[1]);
  }
  return ids;
}

function htmlPathForSlug(slug) {
  if (!slug) return path.join(distDir, 'index.html');
  return path.join(distDir, slug, 'index.html');
}

function decodeHtmlAttr(val) {
  return val
    .replace(/&amp;/g, '&')
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&quot;/g, '"')
    .replace(/&#39;/g, "'");
}

function verifyBuiltHtml() {
  const cleanBase = base.endsWith('/') ? base : `${base}/`;
  const allSlugs = ['', ...sectionPages.map((s) => s.slug), ...articles.map((a) => a.slug)];
  const idMap = new Map();

  // Pass 1: validate each page exists, has exactly one <h1>, zero duplicate IDs, and all legacy anchors exist.
  for (const slug of allSlugs) {
    const htmlPath = htmlPathForSlug(slug);
    assert(existsSync(htmlPath), `Missing built HTML page for "${slug || '/'}": ${htmlPath}`);
    const html = readFileSync(htmlPath, 'utf8');

    const h1Count = (html.match(/<h1[\s>]/g) || []).length;
    assert.equal(h1Count, 1, `Expected 1 <h1> in "${slug || '/'}", got ${h1Count}`);

    // Collect IDs from rendered HTML, ignoring <script> and <style> blocks
    const stripped = html
      .replace(/<script[\s\S]*?<\/script>/gi, '')
      .replace(/<style[\s\S]*?<\/style>/gi, '')
      .replace(/<svg[\s\S]*?<\/svg>/gi, '');
    const ids = extractHtmlIds(stripped);
    const seen = new Set();
    const dupes = [];
    for (const id of ids) {
      if (seen.has(id)) dupes.push(id);
      seen.add(id);
    }
    assert.equal(dupes.length, 0, `Duplicate HTML id(s) in "${slug || '/'}": ${[...new Set(dupes)].join(', ')}`);
    idMap.set(slug, seen);

    const expectedAnchors = legacyAnchors[slug] || [];
    for (const anchor of expectedAnchors) {
      assert(
        seen.has(anchor.id),
        `Missing legacy anchor #${anchor.id} in built HTML for "${slug}"`
      );
    }
  }

  // Pass 2: verify every internal <a href="${base}..."> resolves to a built file or page + valid #fragment.
  let checkedLinks = 0;
  for (const slug of allSlugs) {
    const html = readFileSync(htmlPathForSlug(slug), 'utf8').replace(/<script[\s\S]*?<\/script>/gi, '');
    const re = /<a\b[^>]*\bhref="([^"]+)"/gi;
    let m;
    while ((m = re.exec(html)) !== null) {
      const href = decodeHtmlAttr(m[1]);
      if (href.startsWith('#')) {
        const frag = href.slice(1);
        if (frag) {
          assert(idMap.get(slug)?.has(frag), `Broken same-page anchor "#${frag}" on "${slug || '/'}"`);
        }
        continue;
      }
      if (!href.startsWith(cleanBase)) continue;
      checkedLinks++;
      const [pathname, hash] = href.split('#');
      const rel = pathname.slice(cleanBase.length);
      if (rel === '' || rel === 'index.html') {
        if (hash) assert(idMap.get('')?.has(hash), `Broken anchor "${href}" from "${slug || '/'}"`);
        continue;
      }
      if (rel.endsWith('.md') || rel.endsWith('.txt') || rel.endsWith('.svg') || rel.endsWith('.woff2')) {
        const fileTarget = path.join(distDir, rel);
        assert(existsSync(fileTarget), `Missing linked asset "${href}" from "${slug || '/'}"`);
        continue;
      }
      const targetSlug = rel.replace(/\/+$/, '');
      const targetFile = htmlPathForSlug(targetSlug);
      assert(existsSync(targetFile), `Broken internal link "${href}" from "${slug || '/'}"`);
      if (hash) {
        assert(idMap.get(targetSlug)?.has(hash), `Broken internal anchor "${href}" from "${slug || '/'}"`);
      }
    }
  }

  console.log(
    `Built HTML OK: ${allSlugs.length} pages, ${Object.values(legacyAnchors).reduce((s, l) => s + l.length, 0)} legacy anchors, ${checkedLinks} internal links verified.`
  );
}

cpSync(fontsSrcDir, path.join(distDir, 'fonts'), { recursive: true });
exportMarkdownAndIndex();
verifyBuiltHtml();
