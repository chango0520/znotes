import assert from 'node:assert/strict';
import { mkdirSync } from 'node:fs';
import { chromium } from 'playwright';
import { articles, base, sectionPages, sections } from '../src/catalog.mjs';

const origin = 'http://127.0.0.1:4173';
const url = origin + base;
const pilotSlugs = ['syntax', 'stdlib/allocators', 'projects/mini-pi-core'];
const anchorProbes = [
  'syntax/#anyopaque',
  'stdlib/io/#files',
  'stdlib/fs/#atomic',
  'stdlib/data-structures/#lru-design',
  'stdlib/data-structures/#task-queue',
  'stdlib/concurrency/#thread-pool',
  'advanced/build-zig/#deps-zon',
  'advanced/build-zig/#c-interop',
];
const searchTerms = [
  '分配器',
  '内存泄漏',
  'ArenaAllocator',
  '@ptrCast',
  'std.Io',
  'Io.Writer.Allocating',
  'error.StreamTooLong',
];

const browser = await chromium.launch();
mkdirSync('shots', { recursive: true });

try {
  // Primary responsive + interactive matrix (preserving Phase 1 mobile/desktop baseline)
  for (const [width, height, colorScheme] of [
    [360, 660, 'dark'],
    [390, 930, 'light'],
    [1024, 800, 'dark'],
    [1440, 930, 'dark'],
    [320, 930, 'dark'],
  ]) {
    const isPhone = width < 800;
    const page = await browser.newPage({
      viewport: { width, height },
      hasTouch: isPhone,
      isMobile: isPhone,
      colorScheme,
      permissions: ['clipboard-read', 'clipboard-write'],
    });
    page.setDefaultTimeout(8000);
    const errors = [];

    const checkBar = async (selectors) => {
      let edge = 0;
      for (const selector of selectors) {
        const box = await page.locator(selector).boundingBox();
        assert(
          box && box.x >= edge && box.x + box.width <= width + 1 && box.y + box.height <= 57,
          `${selector} ${width} overlaps or exceeds toolbar: ${JSON.stringify(box)} prev=${edge}`
        );
        edge = box.x + box.width + 4;
      }
    };

    page.on('pageerror', (e) => errors.push(e.message));
    page.on('response', (r) => {
      if (r.status() >= 400) errors.push(`${r.status()} ${r.url()}`);
    });

    // Core sample pages checked deeply at every viewport
    const checkedSlugs = ['', 'stdlib', ...pilotSlugs];
    if (width === 360 || width === 1440) {
      // Also capture build-zig (directory example command) & a section index
      checkedSlugs.push('advanced/build-zig', 'stdlib/io');
    }

    for (const slug of checkedSlugs) {
      await page.goto(url + (slug ? `${slug}/` : ''));
      await page.evaluate(() => document.fonts.ready);
      const shotName = `${width}-${slug.replace(/\//g, '-') || 'home'}.png`;
      await page.screenshot({ path: `shots/${shotName}` });
      assert.equal(await page.locator('h1').count(), 1, slug || 'home');
      const sw = await page.evaluate(() => document.documentElement.scrollWidth);
      assert(sw <= width + 1, `${slug || 'home'} at ${width}px overflows to ${sw}`);
      assert.equal(await page.locator('html').getAttribute('data-theme'), colorScheme);

      if (isPhone) {
        const search = 'site-search [data-open-modal]';
        if (!slug) {
          const theme = 'header starlight-theme-select select';
          await page.locator(theme).focus();
          await checkBar(['.brand', search, theme]);
          await page.selectOption(theme, colorScheme === 'dark' ? 'light' : 'dark');
          assert.notEqual(await page.locator('html').getAttribute('data-theme'), colorScheme);
          await page.selectOption(theme, 'auto');
        } else {
          const isSection = sectionPages.some((s) => s.slug === slug);
          if (!isSection) {
            await checkBar(['.brand', search, 'mobile-starlight-toc summary', '.sl-menu-button']);
            assert.equal(await page.locator('.main-frame').evaluate((el) => getComputedStyle(el).paddingTop), '56px');
            const covers = await page.locator('.expressive-code .copy button').evaluateAll((btns) =>
              btns.filter((b) => {
                const first = b.closest('figure').querySelector('pre .ec-line');
                return first && b.getBoundingClientRect().bottom > first.getBoundingClientRect().top + 1;
              }).length
            );
            assert.equal(covers, 0, `${slug} copy buttons covering code: ${covers}`);
          } else {
            await checkBar(['.brand', search, 'mobile-starlight-toc summary', '.sl-menu-button']);
          }
        }

        if (slug === 'syntax') {
          const toc = page.locator('mobile-starlight-toc');
          await toc.locator('summary').tap();
          await toc.locator('.dropdown').waitFor({ state: 'visible' });
          await page.screenshot({ path: `shots/${width}-toc.png`, animations: 'disabled' });
          await toc.locator('.dropdown a').filter({ hasText: '变量、特殊类型' }).first().tap();
          await toc.locator('.dropdown').waitFor({ state: 'hidden' });
          await page.screenshot({ path: `shots/${width}-code.png`, animations: 'disabled' });

          const y = await page.evaluate(() => scrollY);
          assert(y > 0, 'Expected scrollY > 0 after tapping TOC item');

          await toc.locator('summary').tap();
          await page.screenshot({ path: `shots/${width}-glass-toc.png`, animations: 'disabled' });
          const veil = await toc.locator('nav').evaluate((el) => getComputedStyle(el, '::before').backdropFilter);
          assert.match(veil, /blur/);
          await page.touchscreen.tap(width / 2, page.viewportSize().height - 12);
          await toc.locator('.dropdown').waitFor({ state: 'hidden' });
          assert.equal(await page.evaluate(() => scrollY), y);

          await page.locator(search).tap();
          const dialog = page.locator('site-search dialog');
          await dialog.locator('input').first().waitFor();
          await page.waitForTimeout(200);
          const topBefore = await dialog.evaluate((el) => Math.round(el.getBoundingClientRect().top));
          const origSize = page.viewportSize();
          await page.setViewportSize({ width: origSize.width, height: Math.max(360, origSize.height - 260) });
          await page.waitForTimeout(100);
          const topAfter = await dialog.evaluate((el) => Math.round(el.getBoundingClientRect().top));
          assert.equal(topAfter, topBefore, `Search dialog top drifted on keyboard resize: ${topBefore} -> ${topAfter}`);
          await page.setViewportSize(origSize);
          await page.waitForTimeout(100);
          await page.screenshot({ path: `shots/${width}-glass-search.png`, animations: 'disabled' });
          assert.match(await dialog.evaluate((el) => getComputedStyle(el, '::backdrop').backdropFilter), /blur/);
          await page.touchscreen.tap(width / 2, page.viewportSize().height - 12);
          await dialog.waitFor({ state: 'hidden' });
          assert.equal(await page.evaluate(() => scrollY), y);

          await page.locator('.sl-menu-button').tap();
          await page.locator('#starlight__sidebar:popover-open').waitFor();
          await page.keyboard.press('Escape');
          await page.locator('#starlight__sidebar').waitFor({ state: 'hidden' });

          const copy = page.locator('figure:not(.has-title,.is-terminal) .copy button').first();
          await copy.tap();
          await page.waitForFunction(async () => !(await navigator.clipboard.readText()).startsWith('# '));
        }
      }

      if (!slug) {
        assert.equal(await page.locator('.choices .route-card').count(), 3);
        assert.equal(await page.locator('.section-strip a').count(), sections.length + 1);
        continue;
      }

      const isSection = sectionPages.some((s) => s.slug === slug);
      if (isSection) {
        const expectedCount = articles.filter((a) => a.slug.startsWith(`${slug}/`)).length;
        const sectionLinks = await page.locator(`.sl-markdown-content a[href^="${base}${slug}/"]`).count();
        assert.equal(sectionLinks, expectedCount, `Section ${slug} should list ${expectedCount} articles`);
        continue;
      }

      if (pilotSlugs.includes(slug)) {
        assert((await page.locator('.expressive-code pre').count()) > 0, `${slug} no highlighted code`);
      }

      await page.locator('[data-md]').click();
      await page.getByText('已复制 ✓', { exact: true }).first().waitFor({ timeout: 4500 });
      assert((await page.evaluate(() => navigator.clipboard.readText())).startsWith('# '));
    }

    // Legacy #fragment direct-load + reload + header clearance checks on 360px & 1440px
    if (width === 360 || width === 1440) {
      for (const probe of anchorProbes) {
        const [, hash] = probe.split('#');
        await page.goto(url + probe);
        await page.evaluate(() => document.fonts.ready);
        await page.reload();
        await page.evaluate(() => document.fonts.ready);
        await page.waitForTimeout(150);
        const target = page.locator(`[id="${hash}"]`);
        assert.equal(await target.count(), 1, `Expected unique anchor #${hash} on ${probe}`);
        const headerBottom = await page.locator('header.header').evaluate((el) => el.getBoundingClientRect().bottom);
        const targetTop = await target.evaluate((el) => el.getBoundingClientRect().top);
        assert(
          targetTop >= headerBottom - 2,
          `Anchor ${probe} at ${width}px occluded by header: top=${targetTop} headerBottom=${headerBottom}`
        );
      }
    }

    // Full search verification (Chinese + Zig identifiers + punctuation symbols)
    if (width !== 1024) {
      await page.locator('site-search button[data-open-modal]').click();
      const input = page.locator('dialog input').first();
      for (const term of searchTerms) {
        await input.fill(term);
        await page.waitForTimeout(650);
        await page.locator(`dialog a[href*="${base}"]`).first().waitFor({ timeout: 5000 });
      }
      // Verify search keyword <mark> has a visible non-transparent highlight background
      const markBg = await page.locator('#starlight__search mark').first().evaluate((el) => getComputedStyle(el).backgroundColor);
      assert(markBg && markBg !== 'rgba(0, 0, 0, 0)' && markBg !== 'transparent', `Search <mark> highlight missing background: ${markBg}`);
      await page.screenshot({ path: `shots/${width}-glass-results.png`, animations: 'disabled' });
      await page.keyboard.press('Escape');
      await page.locator('site-search dialog').waitFor({ state: 'hidden' });
    }

    // Check compact prev/next pagination card title font size on mobile
    if (isPhone) {
      await page.goto(url + 'stdlib/');
      const pagSize = await page.locator('.pagination-links .link-title').first().evaluate((el) => parseFloat(getComputedStyle(el).fontSize));
      assert(pagSize <= 18, `Pagination title too large at ${width}px: ${pagSize}px`);
    }

    // Sweep EVERY migrated article & section at 360px and 1440px for reachability, unique H1, and no overflow
    if (width === 360 || width === 1440) {
      const allPages = [...sectionPages.map((s) => s.slug), ...articles.map((a) => a.slug)];
      for (const slug of allPages) {
        await page.goto(url + `${slug}/`);
        assert.equal(await page.locator('h1').count(), 1, `Sweep H1 check failed: ${slug}`);
        const sw = await page.evaluate(() => document.documentElement.scrollWidth);
        assert(sw <= width + 1, `Sweep overflow on ${slug} at ${width}px: ${sw}`);
      }
    }

    assert.deepEqual(errors, [], `Errors at ${width}px: ${errors.join('; ')}`);
    await page.close();
  }
  console.log(`Browser verification passed across 320/360/390/1024/1440 viewports and all ${sectionPages.length + articles.length + 1} pages.`);
} finally {
  await browser.close();
}
