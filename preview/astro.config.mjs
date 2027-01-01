import { defineConfig } from 'astro/config';
import starlight from '@astrojs/starlight';
import { unified } from '@astrojs/markdown-remark';
import { readFileSync } from 'node:fs';
import { base, site, repo, isPreview, buildSidebar } from './src/catalog.mjs';
import { rehypeBaseLinks, rehypeLegacyAnchors } from './src/markdown-plugins.mjs';

const legacyAnchors = JSON.parse(readFileSync(new URL('./src/legacy-anchors.json', import.meta.url), 'utf8'));

const fontFaceCss = [
  `@font-face{font-family:JetBrains;src:url('${base}fonts/JetBrainsMono-Regular.woff2') format('woff2');font-display:swap}`,
  `@font-face{font-family:JetBrains;font-weight:700;src:url('${base}fonts/JetBrainsMono-Bold.woff2') format('woff2');font-display:swap}`,
].join('\n');

const head = [
  { tag: 'style', content: fontFaceCss },
  ...(isPreview ? [{ tag: 'meta', attrs: { name: 'robots', content: 'noindex, nofollow' } }] : []),
];

export default defineConfig({
  site,
  base,
  publicDir: './static',
  trailingSlash: 'always',
  markdown: {
    processor: unified({
      rehypePlugins: [
        [rehypeLegacyAnchors, legacyAnchors],
        [rehypeBaseLinks, base],
      ],
    }),
  },
  integrations: [
    starlight({
      title: 'ZNotes',
      favicon: '/mark.svg',
      locales: { root: { label: '简体中文', lang: 'zh-CN' } },
      head,
      social: [{ icon: 'github', label: 'GitHub', href: repo }],
      customCss: ['./src/styles/notes.css'],
      components: {
        SiteTitle: './src/components/Brand.astro',
        PageTitle: './src/components/Title.astro',
        Hero: './src/components/Home.astro',
      },
      sidebar: buildSidebar(),
      expressiveCode: {
        themes: ['github-dark', 'github-light'],
        styleOverrides: { borderRadius: '0.8rem', codeFontSize: '0.87rem' },
      },
      pagefind: { index: { includeCharacters: '@_' } },
    }),
  ],
});
