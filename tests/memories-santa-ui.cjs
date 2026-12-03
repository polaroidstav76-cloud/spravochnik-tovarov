const {parseHTML}=require('linkedom'),fs=require('fs'),vm=require('vm'),assert=require('assert/strict');
async function fixture(hash,files=[],admin=false){
 const {document,window}=parseHTML(fs.readFileSync('ded-moroz/index.html','utf8')),events={},calls=[];
 window.HTMLElement.prototype.scrollIntoView=function(){};window.HTMLElement.prototype.focus=function(){};window.HTMLElement.prototype.showModal=function(){};window.HTMLElement.prototype.close=function(){};
 window.HTMLElement.prototype.play=function(){return Promise.resolve()};window.HTMLElement.prototype.pause=function(){};
 Object.defineProperty(window.HTMLSelectElement.prototype,"value",{configurable:true,get(){return this._selectedValue ?? this.querySelector("option")?.value ?? ""},set(v){this._selectedValue=v}});
 const fakeWindow={addEventListener:(name,fn)=>events[name]=fn,matchMedia:()=>({matches:true}),open(){}};
 const context={window:fakeWindow,document,console,location:{hash,origin:'https://test',pathname:'/'},crypto:require('crypto').webcrypto,URL,URLSearchParams,setTimeout,clearTimeout,XMLHttpRequest:class{},IntersectionObserver:class{observe(){}},navigator:{clipboard:{writeText:async()=>{}}},confirm:()=>true,
 supabase:{createClient:()=>({auth:{getSession:async()=>({data:{session:admin?{access_token:'admin'}:null}})}})},
 fetch:async(url,args)=>{const b=JSON.parse(args.body);calls.push(b);const result=b.action==='manifest'?{title:'Маша <img src=x onerror=bad()>',intro:'Доброе письмо <script>bad()</script>',theme:'santa',mode:'intro',files}:b.action==='list'?[]:b.action==='status'?{configured:true,free:9999}:b.action==='file'?{href:'https://media.test/video.mp4'}:{};return{ok:true,json:async()=>result};}};
 vm.createContext(context);vm.runInContext(fs.readFileSync('ded-moroz/santa.js','utf8'),context);vm.runInContext(fs.readFileSync('ded-moroz/app.js','utf8'),context);await new Promise(r=>setTimeout(r,10));return{document,calls,context,events};
}
(async()=>{
 let f=await fixture('#santa');assert.equal(f.calls.length,0);assert(f.document.body.classList.contains('theme-santa'));assert.match(f.document.querySelector('h1').textContent,/Деда Мороза/);
 f.document.querySelector('.santa-envelope').onclick();assert.equal(f.document.querySelector('.santa-letter').hidden,false);assert.equal(f.document.querySelector('.santa-welcome').hidden,true);
 await f.document.querySelector('.santa-letter .santa-primary').onclick();assert.match(f.document.querySelector('.santa-empty').textContent,/видеопоздравление/);
 f.context.location.hash='#';await f.events.hashchange();await new Promise(r=>setTimeout(r,5));assert(!f.document.body.classList.contains('theme-santa'));assert(f.document.querySelector('.winter-link'));
 f=await fixture('#/'+ 'a'.repeat(64),[{id:'video1',name:'hello.mp4',mime:'video/mp4',kind:'video',size:10}]);
 assert.equal(f.calls.length,1);assert.equal(f.calls[0].action,'manifest');assert.equal(f.document.querySelector('.santa-letter h2').textContent,'Маша <img src=x onerror=bad()>');assert.equal(f.document.querySelector('.santa-letter script'),null);assert.equal(f.document.querySelector('.santa-letter h2 img'),null);
 f.document.querySelector('.santa-envelope').onclick();await f.document.querySelector('.santa-letter .santa-primary').onclick();await new Promise(r=>setTimeout(r,5));
 assert.equal(f.calls[1].action,'file');assert.equal(f.calls[1].data.token,'a'.repeat(64));assert.equal(f.calls[1].data.file_id,'video1');const video=f.document.querySelector('video');assert(video);assert(video.hasAttribute('playsinline'));assert(video.hasAttribute('controls'));assert.equal(video.src,'https://media.test/video.mp4');
 f.document.querySelector('.santa-text-button').onclick();assert.equal(f.document.querySelector('.santa-gift').hidden,true);assert.equal(f.document.querySelector('.santa-letter').hidden,false);
 f=await fixture('#admin',[],true);const create=[...f.document.querySelectorAll('button')].find(b=>b.textContent==='Поздравление от Деда Мороза');assert(create);create.onclick();assert(f.document.querySelector('option[value="santa"]'));assert.match(f.document.body.textContent,/имени|имя|ребёнку|ребенка/);
 console.log('PASS Santa DOM: offline demo, letter reveal, safe personalized copy, scoped video fetch, native playback, return to letter, route cleanup and admin seasonal creation.');
})().catch(e=>{console.error(e);process.exit(1)});
