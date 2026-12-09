const {chromium}=require('playwright'),assert=require('node:assert/strict'),fs=require('node:fs');
const base='http://127.0.0.1:8795',token='c'.repeat(64),profile='/tmp/cloudshop-crop-test-'+process.pid;
let cropDelay=0,cropFailures=0,finishCalls=0;let original,sourceReads=0,uploaded,offlineDraft=false,originalsFail=false,originalUploads=[];
const f={id:'11111111-1111-4111-8111-111111111111',group_id:'g1',name:'Горизонтальное.png',size:0,status:'ready',crop_revision:0,crop_draft:null,render_id:null,render_settings:null};
const state={id:'o1',branch:'Тухачевского 26/4',phone_hint:'1234',order_number:'',source:'staff',status:'uploading',mode:'same',comment:'',groups:[{id:'g1',label:'15×21',position:1}],files:[f],configured:true,crop_enabled:false,crop_count:0};
let renders={};
async function context(){const ctx=await chromium.launchPersistentContext(profile,{executablePath:'/usr/bin/chromium',headless:true,viewport:{width:390,height:844},args:['--no-sandbox']});
 ctx.on('page',p=>globalThis.cropTestPage=p);
 await ctx.route('**/download.disk.yandex.net/original',async r=>{sourceReads++;await r.fulfill({status:200,contentType:'image/png',body:original,headers:{'Access-Control-Allow-Origin':'*'}});});
 await ctx.route('**/upload.disk.yandex.net/originals/**',async r=>{if(originalsFail){await r.abort();return;}originalUploads.push(r.request().postDataBuffer());await r.fulfill({status:201,body:'',headers:{'Access-Control-Allow-Origin':'*'}});});
 await ctx.route('**/upload.disk.yandex.net/crop/**',async r=>{uploaded=r.request().postDataBuffer();if(cropFailures-->0){await r.abort();return;}if(cropDelay)await new Promise(r=>setTimeout(r,cropDelay));await r.fulfill({status:201,body:''});});
 await ctx.route('**/functions/v1/photo-links',async r=>{if(r.request().method()==='OPTIONS'){await r.fulfill({status:204,headers:{'Access-Control-Allow-Origin':base,'Access-Control-Allow-Methods':'POST, OPTIONS','Access-Control-Allow-Headers':'content-type'}});return;}const {action,data:d}=r.request().postDataJSON();let out={ok:true};
  const target=state.files.find(x=>x.id===d.id)||f;
  switch(action){case 'manifest':out=state;break;case 'reserve':if(!state.files.some(x=>x.id===d.id))state.files.push({...d,status:'pending'});out={href:'https://upload.disk.yandex.net/originals/'+d.id};break;case 'complete_file':state.files.find(x=>x.id===d.id).status='ready';break;case 'crop_enable':state.crop_enabled=true;break;case 'crop_source':out={href:'https://download.disk.yandex.net/original'};break;
   case 'crop_draft':if(offlineDraft){await r.abort();return;}if(d.revision!==(target.crop_revision||0)){await r.fulfill({status:409,contentType:'application/json',body:JSON.stringify({error:'Конфликт черновика'})});return;}target.crop_draft=d.settings;target.crop_revision=(target.crop_revision||0)+1;state.status='uploading';out={revision:target.crop_revision};break;
   case 'crop_reserve':renders[d.render_id]=d;out={href:'https://upload.disk.yandex.net/crop/'+d.render_id};break;
   case 'crop_complete':target.render_id=d.render_id;target.render_settings=renders[d.render_id].settings;state.crop_count=1;break;
   case 'remove_photo':state.files=state.files.filter(x=>x.id!==d.id);break;case 'crop_clear':target.render_id=target.crop_draft=target.render_settings=null;target.crop_revision=(target.crop_revision||0)+1;state.crop_count=0;break;
   case 'finish':finishCalls++;state.status='complete';break;case 'download':out={href:'https://download.disk.yandex.net/ready.zip'};break;
  }await r.fulfill({status:200,contentType:'application/json',headers:{'Access-Control-Allow-Origin':base},body:JSON.stringify(out)});
 });return ctx;}
function jpegMeta(bytes){let i=2,w,h,dpi;while(i+4<bytes.length&&bytes[i]===255){let mark=bytes[i+1],len=bytes.readUInt16BE(i+2);if(mark===0xda)break;if(mark===0xe0&&bytes.toString('ascii',i+4,i+9)==='JFIF\0')dpi=[bytes[i+11],bytes.readUInt16BE(i+12),bytes.readUInt16BE(i+14)];if([0xc0,0xc1,0xc2].includes(mark)){h=bytes.readUInt16BE(i+5);w=bytes.readUInt16BE(i+7);}i+=2+len;}return {w,h,dpi};}
(async()=>{let ctx=await context(),page=await ctx.newPage();await page.goto(base+'/photos.html#'+token);
 const data=await page.evaluate(async()=>{const c=document.createElement('canvas');c.width=800;c.height=500;const x=c.getContext('2d');x.fillStyle='#f00';x.fillRect(0,0,400,500);x.fillStyle='#00f';x.fillRect(400,0,400,500);return c.toDataURL('image/png').split(',')[1];});original=Buffer.from(data,'base64');f.size=original.length;await page.reload();
 await page.locator('button.photo-tile').first().click();await page.getByRole('combobox',{name:'Размер фото'}).waitFor();
 assert.equal(await page.getByRole('combobox',{name:'Размер фото'}).inputValue(),'15x21');assert.equal(await page.locator('.crop-custom').isVisible(),false);assert.equal(await page.getByRole('button',{name:'Готово',exact:true}).count(),1);assert.equal(await page.locator('.crop-image-wrap .crop-photo-nav button').count(),2);
 await page.evaluate(()=>{const c=document.querySelector('.crop-stage canvas');c.setPointerCapture=()=>{};for(const [type,x] of [['pointerdown',250],['pointermove',140],['pointerup',140]])c.dispatchEvent(new PointerEvent(type,{pointerId:1,pointerType:'touch',clientX:x,clientY:100,bubbles:true}));});
 await page.getByRole('button',{name:'Готово',exact:true}).click();await page.waitForFunction(()=>!PhotoLinks.cropsPending);await page.evaluate(()=>PhotoLinks.beforePhotoFinish());assert.equal(f.crop_draft,null,'Viewing and closing a photo must not crop it');assert.equal(f.render_id,null);
 await page.locator('button.photo-tile').first().click();await page.getByRole('combobox',{name:'Размер фото'}).waitFor();
 await page.getByRole('combobox',{name:'Размер фото'}).selectOption('15x21');await page.evaluate(()=>{const x=document.querySelector('[aria-label="Масштаб фото"]');x.value='2';x.dispatchEvent(new Event('input'));});await page.waitForTimeout(1600);assert.equal(f.crop_draft.orientation,'landscape');assert.equal(f.crop_draft.zoom,2);
 offlineDraft=true;await page.evaluate(()=>{const x=document.querySelector('[aria-label="Масштаб фото"]');x.value='2.34';x.dispatchEvent(new Event('input'));});await page.waitForTimeout(50);await ctx.close();
 offlineDraft=false;ctx=await context();page=await ctx.newPage();await page.goto(base+'/photos.html#'+token);await page.locator('button.photo-tile').first().click();await page.locator('[aria-label="Масштаб фото"]').waitFor({state:'attached'});assert.equal(await page.locator('[aria-label="Масштаб фото"]').inputValue(),'2.34','unsaved edit survives closing the browser');
 assert.ok(sourceReads<=2,'original restored from IndexedDB after initial preview');
 await page.getByRole('button',{name:'Повернуть размер',exact:true}).click();await page.getByRole('button',{name:'Повернуть фото',exact:true}).click();cropDelay=1500;const closedAt=Date.now();await page.getByRole('button',{name:'Готово',exact:true}).first().click();assert.ok(Date.now()-closedAt<1000,'Done closes without waiting for upload');await page.locator('.photo-background-status').waitFor({state:'visible'});await page.locator('.photo-crop-dialog').waitFor({state:'detached',timeout:30000});
 await page.waitForFunction(()=>!PhotoLinks.cropsPending);assert.ok(uploaded);assert.deepEqual(jpegMeta(uploaded),{w:1772,h:2480,dpi:[1,300,300]});assert.equal(state.crop_count,1);cropDelay=0;
 await page.locator('button.photo-tile').first().click();await page.getByRole('combobox',{name:'Размер фото'}).selectOption('p:8x8');await page.getByRole('button',{name:'Готово',exact:true}).first().click();await page.locator('.photo-crop-dialog').waitFor({state:'detached',timeout:30000});await page.waitForFunction(()=>!PhotoLinks.cropsPending);assert.deepEqual(jpegMeta(uploaded),{w:898,h:898,dpi:[1,300,300]});
 const sizes=await page.evaluate(()=>PhotoLinks.crop.formats.map(f=>({key:f.key,...PhotoLinks.crop.dimensions({format:f.key,orientation:'portrait'})})));assert.equal(sizes.length,11);assert.deepEqual(sizes.find(f=>f.key==='30x40'),{key:'30x40',width:3543,height:4724});
 await page.screenshot({path:'/tmp/photo-crop-mobile-list.png',fullPage:true});await page.locator('button.photo-tile').first().click();await page.locator('[aria-label="Масштаб фото"]').waitFor({state:'attached'});await page.screenshot({path:'/tmp/photo-crop-mobile-editor.png',fullPage:true});assert.equal(await page.evaluate(()=>document.documentElement.scrollWidth>innerWidth),false);
 await page.getByRole('button',{name:'Вернуть оригинал фото',exact:true}).click();await page.locator('.photo-crop-dialog').waitFor({state:'detached'});assert.equal(state.crop_count,0);assert.equal(state.files.length,1);assert.equal(f.crop_draft,null);assert.equal(f.render_id,null);assert.equal(f.render_settings,null,'Return original clears the rendered crop rather than rendering defaults');
 originalsFail=true;await page.locator('input[type=file]').setInputFiles({name:'Не успели загрузить.png',mimeType:'image/png',buffer:original});await page.waitForFunction(async()=> (await PhotoLinks.local.list(location.hash.slice(1),'original')).some(row=>row.value.pending&&row.value.file.name==='Не успели загрузить.png'));await page.waitForTimeout(120);await ctx.close();
 originalsFail=false;ctx=await context();page=await ctx.newPage();await page.goto(base+'/photos.html#'+token);await page.waitForFunction(()=>document.querySelector('#photoUploadSummary')?.textContent.includes('Сохранено 2 фото'),{},{timeout:20000});assert.deepEqual(originalUploads.at(-1),original,'pending original resumes automatically with identical bytes after browser restart');

 await page.locator('button.photo-tile').first().click();

 const countBefore=state.files.length;state.files.push({...f,id:'44444444-4444-4444-8444-444444444444',name:'Догруженное.png',crop_revision:0,crop_draft:null,render_id:null,render_settings:null});await page.evaluate(()=>window.dispatchEvent(new Event('photo:refresh')));await page.waitForFunction(n=>document.querySelector('.photo-crop-dialog h2')?.textContent.endsWith('из '+n),countBefore+1);assert.equal(await page.locator('.photo-crop-dialog').count(),1,'editor updates file count without closing');
 await page.getByRole('combobox',{name:'Размер фото'}).selectOption('custom');
 await page.getByRole('spinbutton',{name:'Ширина в сантиметрах'}).fill('12');await page.getByRole('spinbutton',{name:'Высота в сантиметрах'}).fill('18');
 await page.getByRole('button',{name:'Белые поля',exact:true}).click();
 const before=Number(await page.locator('[aria-label="Масштаб фото"]').inputValue());const canvas=page.locator('.crop-stage canvas');await canvas.hover();await page.mouse.wheel(0,-100);await page.waitForTimeout(750);assert.ok(Number(await page.locator('[aria-label="Масштаб фото"]').inputValue())>before,'wheel zooms');
 await page.evaluate(()=>{const x=document.querySelector('[aria-label="Масштаб фото"]');x.value='1';x.dispatchEvent(new Event('input'));});
 await page.locator('.crop-stage canvas').focus();await page.keyboard.press('ArrowRight');await page.waitForFunction(()=>document.querySelector('.photo-crop-dialog h2')?.textContent.includes('Фото 2'));
 await page.waitForFunction(()=>!PhotoLinks.cropsPending);assert.equal(f.render_settings.format,'custom');assert.equal(f.render_settings.fit,'white');assert.deepEqual(jpegMeta(uploaded),{w:2126,h:1417,dpi:[1,300,300]},'custom cm export has correct print pixels');
 await page.getByRole('button',{name:'Размытые поля',exact:true}).click();
 await page.getByRole('button',{name:'Применить размер и поля ко всем фото'}).click();await page.getByRole('button',{name:'Готово',exact:true}).first().click();await page.waitForFunction(()=>!PhotoLinks.cropsPending,{},{timeout:30000});assert.equal(state.files[0].render_settings.fit,'blur');assert.equal(state.files[1].render_settings.fit,'blur');

 state.files.push({...f,id:'33333333-3333-4333-8333-333333333333',name:'Позже загруженное.png',crop_revision:0,crop_draft:null,render_id:null,render_settings:null});await page.evaluate(()=>window.dispatchEvent(new Event('photo:refresh')));await page.waitForFunction(()=>PhotoLinks.cropsPending);
 for(let i=0;i<60&&!state.files.at(-1).render_id;i++)await page.waitForTimeout(250);assert.equal(state.files.at(-1).render_settings?.fit,'blur','bulk settings automatically apply to later uploads');

 await page.waitForFunction(()=>!PhotoLinks.cropsPending);page.once('dialog',d=>d.accept());await page.locator('.photo-tile-item').last().getByRole('button',{name:'Удалить',exact:true}).click();for(let i=0;i<30&&state.files.some(x=>x.id==='33333333-3333-4333-8333-333333333333');i++)await page.waitForTimeout(100);assert.equal(state.files.some(x=>x.id==='33333333-3333-4333-8333-333333333333'),false,'client can remove an unwanted ready photo');
 await page.waitForFunction(()=>!PhotoLinks.cropsPending);
 // A late manifest response must not make a confirmed render appear unfinished.
 await page.evaluate(stale=>window.dispatchEvent(new CustomEvent('photo:manifest',{detail:stale})),{...state,files:state.files.map(x=>({...x,render_settings:null,render_id:null}))});
 await page.evaluate(()=>PhotoLinks.beforePhotoFinish());
 assert.equal(finishCalls,0,'Preflight does not finish behind the client’s back');
 // Recover a JPEG whose draft reached the server but whose transfer was interrupted.
 const desired={...f.crop_draft,fit:'white'};f.crop_draft=desired;f.crop_revision++;
 await page.evaluate(({token,id,settings,revision})=>localStorage.setItem('photo-crop:'+token+':'+id,JSON.stringify({settings,revision,unsynced:false})),{token,id:f.id,settings:desired,revision:f.crop_revision});
 await page.reload();await page.locator('#photoFinish').waitFor();cropFailures=2;
 await page.getByRole('button',{name:'Завершить загрузку фото',exact:true}).click();
 await page.waitForFunction(()=>document.querySelector('.photo-success'),{},{timeout:30000});
 assert.equal(finishCalls,1,'Final submission awaits recovery and successful upload');assert.equal(f.render_settings.fit,'white','The client crop survives recovery');
 // A cache from an older revision does not block a newer server render or replace it.
 await page.evaluate(({token,id,revision})=>localStorage.setItem('photo-crop:'+token+':'+id,JSON.stringify({settings:{format:'10x15',zoom:5},revision:revision-1,unsynced:false})),{token,id:f.id,revision:f.crop_revision});
 await page.evaluate(()=>PhotoLinks.beforePhotoFinish());assert.equal(f.render_settings.fit,'white');
 // A real conflicting local edit must remain protected instead of being silently dropped.
 await page.evaluate(({token,id,revision})=>localStorage.setItem('photo-crop:'+token+':'+id,JSON.stringify({settings:{format:'10x15',zoom:5},revision:revision-1,unsynced:true})),{token,id:f.id,revision:f.crop_revision});
 const conflict=await page.evaluate(async()=>{try{await PhotoLinks.beforePhotoFinish();return '';}catch(e){return e.message;}});assert.match(conflict,/другой вкладке/);assert.equal(finishCalls,1);
 await page.evaluate(({token,id})=>localStorage.removeItem('photo-crop:'+token+':'+id),{token,id:f.id});
 state.status='complete';await page.reload();await page.waitForTimeout(400);assert.equal(await page.getByRole('button',{name:'Обрезать фото и добавить поля',exact:true}).count(),0,'no crop offer on completed/main screen');
 await ctx.close();fs.rmSync(profile,{recursive:true,force:true});console.log('PASS crop: optional per-photo editor, automatic landscape, rotation, browser restart with unsaved draft/original, JPG pixel dimensions and 300 dpi, Polaroid frames, 11 formats, original retention, mobile layout, stale manifests, automatic finish recovery with interrupted transfer, stale cache and protected conflicting edits.');
})().catch(async e=>{console.error(e);console.error(JSON.stringify({state,originalUploads:originalUploads.length}));try{console.error(await globalThis.cropTestPage?.evaluate(()=>({summary:document.querySelector('#photoUploadSummary')?.textContent,error:document.querySelector('#photoError')?.textContent,files:[...document.querySelectorAll('.photo-file')].map(e=>e.textContent)})));}catch{}process.exit(1)});
