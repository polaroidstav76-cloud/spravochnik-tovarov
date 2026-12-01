const fs=require('node:fs'),vm=require('node:vm'),assert=require('node:assert/strict'),{parseHTML}=require('linkedom');
const src=fs.readFileSync('index.html','utf8'),{document}=parseHTML('<div id="catalogOptionRows"></div>');
const c={document,crypto:require('node:crypto').webcrypto,$:id=>document.getElementById(id),salesMoney:n=>String(n),esc:s=>String(s??'').replaceAll('&','&amp;').replaceAll('<','&lt;').replaceAll('"','&quot;'),salesCatalog:[{id:1,name:'Меню',price:100,price_options:[{id:'easy',name:'Лёгкий',price:500},{id:'hard',name:'Сложный',price:1500}]},{id:2,price:200}],saleDraft:[{catalogId:1,quantity:1,unitPrice:0}],v4Price:(c,q)=>q>=10?90:c.price,renderSaleDraft:()=>{},saleVariantSelectHtml:()=>'',updateSaleTotal:()=>{},maybeUpsell:()=>{}};
vm.createContext(c);vm.runInContext(src.slice(src.indexOf('function catalogDisplayPrice('),src.indexOf('function wholesaleInputs(')),c);
vm.runInContext(src.slice(src.indexOf('function saleRowHtml(i){const p=saleDraft[i],cat=',src.indexOf('function saleRepriceVariants(')),src.indexOf('window.updateSaleTotal=',src.indexOf('function saleRepriceVariants('))),c);
c.setCatalogPriceOptions(c.salesCatalog[0]);assert.equal(c.readCatalogPriceOptions().length,2);c.addCatalogPriceOption({name:'Средний',price:1000});assert.equal(c.readCatalogPriceOptions()[2].price,1000);c.setCatalogPriceOptions();assert.equal(c.readCatalogPriceOptions().length,0);
assert(c.salePriceOptionHtml(0,c.salesCatalog[0]).includes('выберите вариант'));c.salePriceOptionPick(0,'easy');assert.equal(c.saleDraft[0].unitPrice,500);c.salePriceOptionPick(0,'hard');assert.equal(c.saleDraft[0].unitPrice,1500);
const {document:row}=parseHTML(c.saleRowHtml(0));const qty=row.querySelector('input');qty.value='12';const h=qty.getAttribute('oninput');c.input=qty;vm.runInContext('(function(){'+h+'}).call(input)',c);assert.equal(c.saleDraft[0].unitPrice,1500);assert.equal(c.saleDraft[0].quantity,12);
assert.equal(c.salePriceForDraft({catalogId:2,quantity:12}),90);assert.equal(c.salePriceOptionHtml(0,c.salesCatalog[1]),'');c.salePriceOptionPick(0,'');assert.equal(c.saleDraft[0].unitPrice,0);
assert(src.includes('price_option_id:x.priceOptionId||null'));assert(src.includes('const missingOption='));console.log('PASS option editor, choices 500/1500, quantity preserves chosen price, ordinary wholesale, required choice and checkout payload');

assert.equal(c.catalogDisplayPrice(c.salesCatalog[0]),'от 500');assert.equal(c.catalogDisplayPrice(c.salesCatalog[1]),'200');console.log('PASS minimum variant price and unchanged plain price');

const manual={id:'manual',name:'Ручной',price:150,photo_tiers:[{max_photos:5,price:150},{max_photos:10,price:200},{max_photos:20,price:350},{max_photos:30,price:500},{max_photos:null,price:1000}]};
for(const [n,price] of [[1,150],[5,150],[6,200],[10,200],[11,350],[20,350],[21,500],[30,500],[31,1000],[1000,1000]])assert.equal(c.saleOptionPrice(manual,n),price);
for(const n of [null,0,-1,1.5,1000001])assert.equal(c.saleOptionPrice(manual,n),0);
c.salesCatalog[0].price_options=[manual];c.setCatalogPriceOptions(c.salesCatalog[0]);assert.equal(c.readCatalogPriceOptions()[0].photo_tiers.length,5,'editing preserves photo tariffs');
c.salePriceOptionPick(0,'manual');assert(c.salePhotoCountHtml(0,c.salesCatalog[0]).includes('Количество фото'));c.salePhotoCountPick(0,'8');assert.equal(c.saleDraft[0].unitPrice,200);assert.equal(c.saleDraft[0].photoCount,8);assert.equal(c.catalogDisplayPrice(c.salesCatalog[0]),'от 150');console.log('PASS collage boundaries, invalid counts, count input, tariff persistence and minimum price');

assert(c.salePriceOptionHtml(0,c.salesCatalog[0]).includes('sale-photo-count'));assert(src.includes('if(missingPhotoCount)'));console.log('PASS photo count input attached to sale selector and checkout requires count');

// Exercise the real total updater, including nested photo fields and multiple sale rows.
c.window=c;c.saleGrossTotal=()=>c.saleDraft.reduce((n,p)=>n+p.quantity*p.unitPrice,0);c.salePointsUsed=()=>0;c.updateCashChange=()=>{};
for(const id of ['saleDiscountPercent','saleGrossTotal','salePointsMax','saleLoyaltyDiscount','saleTotal','openSplitPaymentBtn','salePayment']){const el=document.createElement('input');el.id=id;document.body.append(el)}
c.saleDraft=[{catalogId:1,quantity:2,unitPrice:200,priceOptionId:'manual',photoCount:8},{catalogId:2,quantity:3,unitPrice:200}];
const box=document.createElement('div');box.innerHTML=c.saleDraft.map((_,i)=>c.saleRowHtml(i)).join('');document.body.append(box);
const start=src.indexOf('window.updateSaleTotal=',src.indexOf('function saleRepriceVariants('));vm.runInContext(src.slice(start,src.indexOf('function updateCashChange(){',start)),c);
const photo=box.querySelector('.sale-photo-count');
for(const value of ['3','31','', '1','10','11','20','21','30']){photo.value=value;c.salePhotoCountPick(0,value,photo);assert.equal(photo.value,value,'Recalculating totals must preserve visible typed digits');assert.equal(c.saleDraft[0].photoCount,value===''?null:Number(value));const totals=box.querySelectorAll('.sales-item-row > .field:nth-child(4) > input');assert.equal(totals.length,2);assert.equal(totals[0].value,String(2*c.saleOptionPrice(manual,value)));assert.equal(totals[1].value,'600');}
console.log('PASS real total updater preserves photo typing, empty input, correct band prices and totals of multiple rows');

c.saleGrossTotal=()=>c.saleDraft.reduce((n,p)=>n+c.saleLineAmount(p),0);
c.saleDraft[0].quantity=3;c.saleManualMoney(0,'amount','100');assert.equal(c.saleDraft[0].unitPrice,33.33);assert.equal(c.saleLineAmount(c.saleDraft[0]),100);assert.equal(document.getElementById('saleTotal').textContent,'700');
c.saleManualMoney(0,'price','77');assert.equal(c.saleDraft[0].manualLineTotal,null);assert.equal(c.saleLineAmount(c.saleDraft[0]),231);assert.equal(c.saleDraft[0].manualPrice,true);c.salePhotoCountPick(0,'31');assert.equal(c.saleDraft[0].unitPrice,77,'Photo recalculation preserves manual exception');
assert(!parseHTML(c.saleRowHtml(0)).document.querySelector('.sales-item-row > .field:nth-child(3) > input').hasAttribute('readonly'));assert(!parseHTML(c.saleRowHtml(0)).document.querySelector('.sale-line-amount').hasAttribute('readonly'));
vm.runInContext(src.slice(src.indexOf('function saleRepriceVariants(){'),src.indexOf('function saleRowHtml(i){',src.indexOf('function saleRepriceVariants(){'))),c);c.salesCatalog[0].variants=[{id:1}];c.saleDraft[0].vt=0;c.saleRepriceVariants();assert.equal(c.saleDraft[0].unitPrice,77);console.log('PASS manual price for photo and stock variants, exact line amount, editable fields and stable manual exception');
