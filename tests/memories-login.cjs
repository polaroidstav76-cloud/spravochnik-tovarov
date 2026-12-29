const {parseHTML}=require('linkedom'),fs=require('fs'),vm=require('vm'),assert=require('assert/strict');
async function check(error){
 const {document}=parseHTML(fs.readFileSync('ded-moroz/index.html','utf8'));let client,credentials,session=null;const requests=[];
 const context={document,console,window:{addEventListener(){}},location:{hash:'#admin',origin:'https://polaroid-memories.looseporpoise4.chatgpt.site',pathname:'/'},crypto:require('crypto').webcrypto,URL,URLSearchParams,setTimeout,clearTimeout,navigator:{},supabase:{createClient:(url,key,options)=>{client={url,key,options};return{auth:{getSession:async()=>({data:{session}}),signInWithPassword:async value=>{credentials=value;if(!error)session={access_token:'staff-fixture'};return error?{error}:{data:{session:{access_token:'staff-fixture'}}};}}};}},fetch:async(url,args)=>{requests.push(String(url));return{ok:true,json:async()=>[]};}};
 vm.createContext(context);vm.runInContext(fs.readFileSync('ded-moroz/app.js','utf8'),context);await new Promise(r=>setTimeout(r,0));
 assert.equal(client.url,'https://foto-26.ru/api/cloudshop');assert.equal(client.options.auth.storageKey,'polaroid-memories-auth');
 const fields=document.querySelectorAll('.login input');fields[0].value=' admin ';fields[1].value='private-fixture';
 await document.querySelector('.login').onsubmit({preventDefault(){}});
 assert.deepEqual(JSON.parse(JSON.stringify(credentials)),{email:'admin@staff.polaroid.local',password:'private-fixture'});assert.equal(fields[1].value,'');
 if(error){const status=document.querySelector('.status').textContent;assert(status.includes(error.code==='invalid_credentials'?'Проверьте логин и пароль':'Сервис входа временно недоступен'));assert.equal(requests.length,0);assert.equal(document.querySelector('button').disabled,false);}
 else{assert(requests.every(x=>x==='https://foto-26.ru/api/cloudshop/functions/v1/memories'));assert(document.querySelector('.admin-head'));}
}
(async()=>{await check({code:'invalid_credentials',status:400});await check({code:'unexpected_failure',status:503});await check({name:'AuthRetryableFetchError',status:0});await check(null);console.log('PASS memories login: FirstVDS endpoint, preserved session key, password cleared, success loads dashboard, network failures distinct from wrong credentials.');})().catch(e=>{console.error(e);process.exit(1)});
