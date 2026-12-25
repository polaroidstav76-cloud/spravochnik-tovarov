import {readFile,writeFile} from 'node:fs/promises';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
const root=path.dirname(path.dirname(fileURLToPath(import.meta.url))),file=path.join(root,'index.html');
let html=await readFile(file,'utf8');
const safe=name=>!name.includes(':')&&!name.startsWith('/')&&!name.split('/').includes('..');
for(const match of [...html.matchAll(/<script src="([^"]+)"><\/script>/g)]){const name=match[1].split('?')[0];if(!safe(name))continue;html=html.replace(match[0],()=>'<script data-cloudshop-embedded="'+name+'">\n</script>');}
for(const match of [...html.matchAll(/<link rel="stylesheet" href="([^"]+)">/g)]){const name=match[1].split('?')[0];if(!safe(name))continue;html=html.replace(match[0],()=>'<style data-cloudshop-embedded="'+name+'">\n</style>');}
for(const match of [...html.matchAll(/<(script|style) data-cloudshop-embedded="([^"]+)">[\s\S]*?<\/\1>/g)]){
 const [,tag,name]=match;if(!safe(name))throw Error('Invalid bootstrap path');
 let source=await readFile(path.join(root,name),'utf8');
 if(name==='vendor/fonts.css')source=source.replaceAll('./fonts/','vendor/fonts/');
 source=source.replace(new RegExp('</'+tag,'gi'),'<\\/'+tag);
 html=html.replace(match[0],()=>'<'+tag+' data-cloudshop-embedded="'+name+'">\n'+source+'\n</'+tag+'>');
}
await writeFile(file,html);await writeFile(path.join(root,'reopen.htm'),html);console.log('Atomic startup dependencies updated');
