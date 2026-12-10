process.chdir(require('node:path').join(__dirname,'..'));
const fs=require('node:fs'),vm=require('node:vm'),assert=require('node:assert/strict');const {parseHTML}=require('linkedom');
(async()=>{
const html=fs.readFileSync('print-reorders.html','utf8');const {document,window}=parseHTML(html);const code=html.split('<script>')[1].split('</script>')[0];
for(const [id,value] of Object.entries({direction:'wideformat',sides:'1',quantity:'110',branch:'Branch','dispatch-direction':'wideformat'}))Object.defineProperty(document.getElementById(id),'value',{value,writable:true,configurable:true});
const ctx={document,window,console,Date,JSON,String,Number,Array,Set,Map,Promise,Uint8Array,Blob,File,URL,crypto:globalThis.crypto,confirm:()=>false,prompt:()=>null,setInterval:()=>1,setTimeout:()=>1};
window.parent={cloudshopPrintRequest:async path=>path==='/branches'?['Branch']:path==='/admin'?false:path==='/me'?'u':[]};
vm.createContext(ctx);vm.runInContext(code,ctx);await new Promise(setImmediate);
const jpg=new File([new Uint8Array([255,216,255,1,2,3,4,5])],'front.jpg');const back=new File([new Uint8Array([255,216,255,8,7,6,5,4])],'back.jpg');
await assert.rejects(ctx.checkFiles([jpg],'wideformat',1),/TIF/);
const png=new File([new Uint8Array([137,80,78,71,13,10,26,10])],'same.png');await ctx.checkFiles([png,png],'dtf',1);
const direction=document.getElementById('direction');direction.value='business';direction.onchange();const sides=document.getElementById('sides');sides.value='2';sides.onchange();
const input=document.getElementById('files');input.files=[jpg];await input.onchange();assert.equal(vm.runInContext('selectedFiles.length',ctx),1);assert.equal(document.getElementById('quantity').disabled,true);
input.files=[back,png];await input.onchange();assert.equal(vm.runInContext('selectedFiles.length',ctx),1,'Extra set must not erase the first accepted side');
input.files=[back];await input.onchange();assert.equal(vm.runInContext('selectedFiles.length',ctx),2);assert.equal(document.getElementById('quantity').disabled,false);
vm.runInContext("replacement={id:'a',revision:1}",ctx);direction.value='wideformat';direction.onchange();assert.equal(vm.runInContext('replacement',ctx),null);assert.equal(vm.runInContext('selectedFiles.length',ctx),0);
console.log('PASS browser form: container signatures, duplicate DTF names, sequential card sides, extra-set rejection, quantity gate and direction isolation');

const shell=parseHTML('<button id="printReordersBtn"></button><dialog id="printReordersDialog"><iframe></iframe></dialog>');
const uploadDoc=shell.document, uploadWindow=shell.window, statuses=[];uploadDoc.querySelector('iframe').contentWindow={cloudshopPrintUploadStatus:text=>statuses.push(text)};
let attempts=0;const bytes=new Uint8Array([137,80,78,71]);
const uploadCtx={document:uploadDoc,window:uploadWindow,db:{auth:{getUser:async()=>({data:{user:{id:'u'}}})},storage:{from:()=>({upload:async()=>{attempts++;if(attempts===1)throw new TypeError('Failed to fetch');return{error:{statusCode:'409'}}},download:async()=>({data:new Blob([bytes])})})},from:()=>({select:()=>({in:async()=>({data:[]}),eq:()=>({single:async()=>({data:{artifact:{}}})}),order:async()=>({data:[]}),limit:async()=>({data:[]})})}),rpc:async()=>({data:false})},console,Date,JSON,String,Number,Array,Set,Map,Promise,Uint8Array,Blob,Notification:undefined,setInterval:()=>1,setTimeout:callback=>{callback();return 1},clearTimeout:()=>{}};
vm.createContext(uploadCtx);vm.runInContext(fs.readFileSync('cloudshop-reorders.js','utf8'),uploadCtx);
const transfer=await uploadWindow.cloudshopPrintRequest('/'+'a'.repeat(32)+'/file/0',{method:'POST',headers:{'Upload-Offset':'0'},body:new Blob([bytes])});
assert.equal(transfer.offset,bytes.length);assert.equal(attempts,2,'A retry after an uncertain network result must recognize the already stored chunk');assert(statuses.some(text=>text.includes('Повторяем')));
console.log('PASS DTF chunk upload: network retry safely confirms an already stored chunk');
})().catch(error=>{console.error(error);process.exit(1)});
