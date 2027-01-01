import {notes,base,site} from '../src/guide.mjs';
import {readFileSync,writeFileSync,cpSync} from 'node:fs';
import assert from 'node:assert/strict';
const index=['# ZNotes · Zig 中文开发手册（预览）','', '## 试读文章',''];
for(const {slug,label,blurb} of notes){
  const source=readFileSync(`src/content/docs/${slug}.md`,'utf8');
  const old=readFileSync(`../content/${slug}.smd`,'utf8');
  const code=s=>s.split('```').filter((_,i)=>i%2);
  assert.deepEqual(code(source),code(old),slug);
  const clean=source.replace(/^---\ntitle: "(.*)"\n.*?\n---\n/,'# $1\n').replace(/^<div .*class="legacy-anchor"><\/div>\n\n/gm,'').replaceAll('](/znotes/',`](${site}/znotes/`);
  writeFileSync(`dist/${slug}.md`,clean);
  index.push(`- [${label}](${site}${base}${slug}.md): ${blurb}`);
}
writeFileSync('dist/llms.txt',index.join('\n')+'\n');
cpSync('../assets/fonts','dist/fonts',{recursive:true});
