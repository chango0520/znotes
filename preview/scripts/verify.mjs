import {chromium} from 'playwright';
import {base,notes} from '../src/guide.mjs';
import assert from 'node:assert/strict';
import {mkdirSync} from 'node:fs';
const url='http://127.0.0.1:4173'+base;
const browser=await chromium.launch();
mkdirSync('shots',{recursive:true});
try{
 for(const [width, colorScheme] of [[390,'light'],[1440,'dark'],[320,'dark']]){
  const page=await browser.newPage({viewport:{width,height:930},colorScheme,permissions:['clipboard-read','clipboard-write']});
  const errors=[];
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
  assert.deepEqual(errors,[]);
  await page.close();
 }
}finally{await browser.close()}
