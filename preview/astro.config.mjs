import { defineConfig } from 'astro/config';
import starlight from '@astrojs/starlight';
import {base, site, repo, notes} from './src/guide.mjs';
export default defineConfig({
  site, base, publicDir:'./static', trailingSlash:'always',
  integrations:[starlight({
    title:'ZNotes', favicon:'/mark.svg',
    locales:{root:{label:'简体中文',lang:'zh-CN'}},
    head:[{tag:'meta',attrs:{name:'robots',content:'noindex, nofollow'}}],
    social:[{icon:'github',label:'GitHub',href:repo}],
    customCss:['./src/styles/notes.css'],
    components:{SiteTitle:'./src/components/Brand.astro',PageTitle:'./src/components/Title.astro',Hero:'./src/components/Home.astro'},
    sidebar:[...notes.map(n=>({label:n.category,items:[{slug:n.slug,label:n.label}]})),{label:'回到正式站 ↗',link:site+'/znotes/'}],
    expressiveCode:{themes:['github-dark','github-light'],styleOverrides:{borderRadius:'0.8rem',codeFontSize:'0.87rem'}},
    pagefind:{index:{includeCharacters:'@_'}},
  })],
});
