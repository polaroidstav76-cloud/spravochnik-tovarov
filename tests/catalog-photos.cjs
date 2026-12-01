const fs=require('fs'),vm=require('vm'),assert=require('assert/strict');
const s=fs.readFileSync('index.html','utf8');const a=s.indexOf('function catalogPhotoUrls('),b=s.indexOf('function catalogPhotosPaint(',a);const c={esc:s=>String(s).replaceAll('"','&quot;')};vm.createContext(c);vm.runInContext(s.slice(a,b),c);
assert.equal(c.catalogPhotoUrls({photos:[],image_url:'old'}).length,0);
const photos=Array.from({length:150},(_,i)=>'https://example.com/'+i+'.jpg');assert.equal(c.catalogPhotoUrls({photos}).length,150);assert.equal((c.catalogPhotoGallery({photos,name:'Товар'}).match(/<img /g)||[]).length,150);assert(!c.catalogPhotoGallery({photos:['javascript:alert(1)']}).includes('<img'));
console.log('PASS unlimited gallery, removal of last photo, safe URLs');
