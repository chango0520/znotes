import assert from 'node:assert/strict';
import { existsSync, readFileSync, readdirSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { articles, sectionPages, zigVersion } from '../src/catalog.mjs';
import { parseBlocks } from './markdown-utils.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(__dirname, '..');
const docsDir = path.join(repoRoot, 'src/content/docs');

// 1. Every article and section in catalog.mjs must have a Markdown file and valid example path.
const expectedFiles = new Set(['index.md']);
for (const s of sectionPages) {
  const rel = `${s.slug}/index.md`;
  expectedFiles.add(rel);
  assert(existsSync(path.join(docsDir, rel)), `Missing section doc: ${rel}`);
}
for (const a of articles) {
  const rel = `${a.slug}.md`;
  expectedFiles.add(rel);
  const abs = path.join(docsDir, rel);
  assert(existsSync(abs), `Missing article doc: ${rel}`);
  if (a.example) {
    assert(existsSync(path.join(repoRoot, a.example.path)), `Missing example path for ${a.slug}: ${a.example.path}`);
  }
  const body = readFileSync(abs, 'utf8');
  const prose = parseBlocks(body).filter((b) => b.kind === 'prose').map((b) => b.line).join('\n');
  assert(!prose.includes('/znotes/preview/'), `Stale /znotes/preview/ reference found in ${rel}`);
  assert(!prose.includes('legacy-anchor'), `HTML legacy-anchor div found in ${rel}`);
  assert(!prose.includes('$heading.id('), `Unconverted $heading.id() found in ${rel}`);
}

// 2. Ensure required static assets (icon + local fonts) are present in static/.
for (const asset of ['mark.svg', 'fonts/JetBrainsMono-Regular.woff2', 'fonts/JetBrainsMono-Bold.woff2']) {
  assert(existsSync(path.join(repoRoot, 'static', asset)), `Missing static asset: static/${asset}`);
}

// 3. No orphan Markdown files outside catalog.mjs.
function walkMd(dir, rel = '') {
  const out = [];
  for (const e of readdirSync(dir, { withFileTypes: true })) {
    const abs = path.join(dir, e.name);
    const next = rel ? `${rel}/${e.name}` : e.name;
    if (e.isDirectory()) out.push(...walkMd(abs, next));
    else if (e.name.endsWith('.md')) out.push(next.replace(/\\/g, '/'));
  }
  return out;
}

for (const f of walkMd(docsDir)) {
  assert(expectedFiles.has(f), `Orphan Markdown file not registered in catalog.mjs: ${f}`);
}

// 4. Verify legacy-anchors.json has no duplicate IDs within any page.
const legacyAnchors = JSON.parse(readFileSync(path.join(repoRoot, 'src/legacy-anchors.json'), 'utf8'));
let totalAnchors = 0;
for (const [slug, list] of Object.entries(legacyAnchors)) {
  const seen = new Set();
  for (const item of list) {
    assert(!seen.has(item.id), `Duplicate legacy anchor #${item.id} in ${slug}`);
    seen.add(item.id);
    totalAnchors++;
  }
}

console.log(
  `Config check OK: ${articles.length} articles, ${sectionPages.length} sections, ${totalAnchors} legacy anchors, Zig ${zigVersion}.`
);
