import {chromium} from 'playwright';
import {base,notes} from '../src/guide.mjs';
import assert from 'node:assert/strict';
import {mkdirSync} from 'node:fs';
const url='http://127.0.0.1:4173'+base;
const browser=await chromium.launch();
mkdirSync('shots',{recursive:true});
try{
 for(const [width, colorScheme] of [[360,'dark'],[390,'light'],[1440,'dark'],[320,'dark']]){
  const page=await browser.newPage({viewport:{width,height:width===360?660:930},hasTouch:width<800,isMobile:width<800,colorScheme,permissions:['clipboard-read','clipboard-write']});
  page.setDefaultTimeout(6000);
  const errors=[];
  const checkBar=async selectors=>{
    let edge=0;
    for(const selector of selectors){
      const box=await page.locator(selector).boundingBox();
      assert(box && box.x>=edge && box.x+box.width<=width+1 && box.y+box.height<=57,
        `${selector} ${width} overlaps or exceeds toolbar: ${JSON.stringify(box)} prev=${edge}`);
      edge=box.x+box.width+4;
    }
  };
  page.on('pageerror',e=>errors.push(e.message));
  page.on('response',r=>{if(r.status()>=400)errors.push(r.url())});
  for(const slug of ['',...notes.map(n=>n.slug)]){
   await page.goto(url+(slug?slug+'/':''));
   await page.evaluate(()=>document.fonts.ready);
   await page.screenshot({path:`shots/${width}-${slug.replace('/','-')||'home'}.png`});
   assert.equal(await page.locator('h1').count(),1,slug);
   const sw=await page.evaluate(()=>document.documentElement.scrollWidth);
   assert(sw<=width+1,`${slug||'home'} at ${width}px overflows to ${sw}`);
   assert.equal(await page.locator('html').getAttribute('data-theme'),colorScheme);
   if(width<800){
    const search='site-search [data-open-modal]';
    if(!slug){
      const theme='header starlight-theme-select select';
      await page.locator(theme).focus();
      await checkBar(['.brand',search,theme]);
      await page.selectOption(theme,colorScheme==='dark'?'light':'dark');
      assert.notEqual(await page.locator('html').getAttribute('data-theme'),colorScheme);
      await page.selectOption(theme,'auto');
    }else{
      await checkBar(['.brand',search,'mobile-starlight-toc summary','.sl-menu-button']);
      assert.equal(await page.locator('.main-frame').evaluate(el=>getComputedStyle(el).paddingTop),'56px');
      const covers=await page.locator('.expressive-code .copy button').evaluateAll(btns=>btns.filter(b=>{
        const first=b.closest('figure').querySelector('pre .ec-line');
        return first && b.getBoundingClientRect().bottom>first.getBoundingClientRect().top+1;
      }).length);
      assert.equal(covers,0,`${slug} copy buttons covering code: ${covers}`);
    }
    if(slug==='syntax'){
      const toc=page.locator('mobile-starlight-toc');
      await toc.locator('summary').tap();
      await toc.locator('.dropdown').waitFor({state:'visible'});
      await page.screenshot({path:`shots/${width}-toc.png`,animations:'disabled'});
      await toc.locator('.dropdown a').filter({hasText:'变量、特殊类型'}).first().tap();
      await toc.locator('.dropdown').waitFor({state:'hidden'});
      await page.screenshot({path:`shots/${width}-code.png`,animations:'disabled'});
      // Exercise both glass layers from inside the article, not only at scrollY=0.
      const y=await page.evaluate(()=>scrollY);
      assert(y>0);
      await toc.locator('summary').tap();
      await page.screenshot({path:`shots/${width}-glass-toc.png`,animations:'disabled'});
      const veil=await toc.locator('nav').evaluate(el=>getComputedStyle(el,'::before').backdropFilter);
      assert.match(veil,/blur/);
      await page.touchscreen.tap(width/2,page.viewportSize().height-12);
      await toc.locator('.dropdown').waitFor({state:'hidden'});
      assert.equal(await page.evaluate(()=>scrollY),y);
      await page.locator(search).tap();
      const dialog=page.locator('site-search dialog');
      await dialog.locator('input').first().waitFor();
      await page.screenshot({path:`shots/${width}-glass-search.png`,animations:'disabled'});
      assert.match(await dialog.evaluate(el=>getComputedStyle(el,'::backdrop').backdropFilter),/blur/);
      await page.touchscreen.tap(width/2,page.viewportSize().height-12);
      await dialog.waitFor({state:'hidden'});
      assert.equal(await page.evaluate(()=>scrollY),y);
      await page.locator('.sl-menu-button').tap();
      await page.locator('#starlight__sidebar:popover-open').waitFor();
      await page.keyboard.press('Escape');
      await page.locator('#starlight__sidebar').waitFor({state:'hidden'});
      const copy=page.locator('figure:not(.has-title,.is-terminal) .copy button').first();
      await copy.tap();
      await page.waitForFunction(async()=>!(await navigator.clipboard.readText()).startsWith('# '));
    }
   }
   if(!slug){assert.equal(await page.locator('.choices a').count(),3);continue;}
   assert(await page.locator('.expressive-code pre').count()>0,slug+' no highlighted code');
   assert.equal(await page.locator('.legacy-anchor').count(),await page.locator('.sl-markdown-content h2,.sl-markdown-content h3').count());
   await page.locator('[data-md]').click();
   await page.getByText('已复制 ✓',{exact:true}).first().waitFor({timeout:4500});
   assert((await page.evaluate(()=>navigator.clipboard.readText())).startsWith('# '));
  }
  await page.locator('site-search button[data-open-modal]').click();
  const input=page.locator('dialog input').first();
  for(const term of ['分配器','ArenaAllocator','@ptrCast','std.Io']){
   await input.fill(term);
   await page.waitForTimeout(650);
   await page.locator('dialog a[href*="/znotes/preview/"]').first().waitFor({timeout:5000});
  }
  await page.screenshot({path:`shots/${width}-glass-results.png`,animations:'disabled'});
  assert.deepEqual(errors,[]);
  await page.close();
 }
}finally{await browser.close()}
