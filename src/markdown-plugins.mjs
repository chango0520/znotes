function collectText(node) {
  if (!node) return '';
  if (node.type === 'text') return node.value || '';
  if (Array.isArray(node.children)) {
    return node.children.map(collectText).join('');
  }
  return '';
}

function walkHast(node, visit) {
  if (!node) return;
  visit(node);
  if (Array.isArray(node.children)) {
    for (const child of node.children) walkHast(child, visit);
  }
}

function filePathToSlug(filePath) {
  if (!filePath) return null;
  const normalized = filePath.replace(/\\/g, '/');
  const marker = 'src/content/docs/';
  const idx = normalized.indexOf(marker);
  if (idx === -1) return null;
  const rel = normalized.slice(idx + marker.length).replace(/\.(md|mdx)$/, '');
  if (rel === 'index') return '';
  if (rel.endsWith('/index')) return rel.slice(0, -'/index'.length);
  return rel;
}

/**
 * Rehype plugin: inject legacy explicit heading IDs directly onto matching <h2>/<h3> elements
 * BEFORE Astro's built-in rehypeHeadingIds runs, so TOC links, anchor links, and direct #hash
 * URLs all resolve cleanly without HTML <div class="legacy-anchor"> clutter in Markdown.
 */
export function rehypeLegacyAnchors(anchorsBySlug) {
  return function legacyAnchorsTransformer(tree, file) {
    const slug = filePathToSlug(file?.path || file?.history?.[0]);
    if (slug === null) return;
    const expected = anchorsBySlug[slug];
    if (!expected || expected.length === 0) return;

    const byKey = new Map();
    for (const entry of expected) {
      const key = `${entry.depth}:${entry.text}:${entry.occurrence}`;
      byKey.set(key, entry.id);
    }

    const seenOccurrences = new Map();
    const assignedIds = new Set();

    walkHast(tree, (node) => {
      if (node.type !== 'element') return;
      const m = /^h([1-6])$/.exec(node.tagName || '');
      if (!m) return;
      const depth = Number(m[1]);
      const text = collectText(node).trim();
      const occKey = `${depth}:${text}`;
      const occ = seenOccurrences.get(occKey) ?? 0;
      seenOccurrences.set(occKey, occ + 1);

      const legacyId = byKey.get(`${depth}:${text}:${occ}`);
      if (!legacyId) return;

      if (assignedIds.has(legacyId)) {
        throw new Error(`Duplicate legacy heading ID "#${legacyId}" in "${slug}"`);
      }
      assignedIds.add(legacyId);
      node.properties = node.properties || {};
      node.properties.id = legacyId;
    });

    if (assignedIds.size !== expected.length) {
      const missing = expected.filter((e) => !assignedIds.has(e.id)).map((e) => `#${e.id} ("${e.text}")`);
      throw new Error(`Failed to attach legacy heading ID(s) in "${slug}": ${missing.join(', ')}`);
    }
  };
}

/**
 * Rehype plugin: prefix root-relative internal <a href="/..."> links with the configured site base,
 * keeping Markdown source files completely portable between /znotes/preview/ and /znotes/.
 */
export function rehypeBaseLinks(base) {
  const cleanBase = base.endsWith('/') ? base : `${base}/`;
  return function baseLinksTransformer(tree) {
    walkHast(tree, (node) => {
      if (node.type !== 'element' || node.tagName !== 'a') return;
      const href = node.properties?.href;
      if (typeof href !== 'string') return;
      if (!href.startsWith('/') || href.startsWith('//')) return;
      if (href.startsWith(cleanBase)) return;
      node.properties.href = `${cleanBase}${href.slice(1)}`;
    });
  };
}
