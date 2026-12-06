/* Shared setting; capture once per new order. Failed reads prevent opening a new checkout. */
(()=>{
 const core=window.SeasonalPricingCore,$=id=>document.getElementById(id);
 const rpc=db.rpc.bind(db);let enabled=false;
 const rate=()=>typeof salePickup!=='undefined'&&salePickup?0:core.percent(saleContext?.seasonalPercent);
 const applied=()=>window.CommerceCheckout?.isApplied?.()||false;
 async function read(){const r=await rpc('sales_seasonal_pricing',{});if(r.error)throw Error('Не удалось проверить наценку. Проверьте интернет и откройте продажу снова.');enabled=!!r.data.enabled;return enabled;}
 const load=loadSalesSetup;loadSalesSetup=async function(){await read();return load.apply(this,arguments);};
 window.SeasonalPricing={currentPercent:()=>enabled?30:0,rate};
 const line=saleLineAmount;saleLineAmount=function(p){return rate()&&!applied()&&!p._seasonalPriced?core.amount(p,rate()):line(p);};
 const hint=document.createElement('div');hint.id='seasonalSaleHint';hint.className='status';hint.setAttribute('role','status');$('saleGrossTotal').before(hint);
 function show(){const pct=rate();hint.textContent=pct?'В этом заказе действует наценка +30%. Цены с наценкой округлены до целого рубля.':'';
  document.querySelectorAll('#saleItems .sales-item-row').forEach((row,i)=>{const label=row.querySelector(':scope > .field:nth-child(3) > label'),p=saleDraft[i],raise=pct&&!applied()&&!p?._seasonalPriced;if(label)label.textContent=raise?'Цена с наценкой':'Цена';const priceInput=row.querySelector('.sale-unit-price');if(priceInput&&p&&document.activeElement!==priceInput)priceInput.value=raise?core.price(p.unitPrice,pct):p.unitPrice;let note=row.querySelector('.seasonal-unit-note');if(raise&&p){if(!note){note=document.createElement('div');note.className='status seasonal-unit-note';label?.parentElement.append(note);}note.textContent='Базовая цена: '+salesMoney(p.unitPrice);}else note?.remove();const sumLabel=row.querySelector(':scope > .field:nth-child(4) > label');if(sumLabel)sumLabel.textContent=raise?'Сумма с наценкой':'Сумма';});
 }
 const render=window.renderSaleDraft;window.renderSaleDraft=function(){const r=render.apply(this,arguments);show();return r;};
 const total=window.updateSaleTotal;window.updateSaleTotal=function(){const r=total.apply(this,arguments);show();return r;};
 // Manual sum entry is shown with surcharge, so convert it back to its base amount once.
 const money=saleManualMoney;saleManualMoney=function(i,kind,value,input){if(rate()&&!applied()&&!saleDraft[i]?._seasonalPriced){value=Number(String(value).replace(',','.'))/1.3;}return money.call(this,i,kind,value,input);};
 db.rpc=(fn,args,opts)=>{
  if(fn==='commerce_quote'&&args?.p_items?.length)args={...args,p_items:args.p_items.map((i,n)=>n?i:{...i,_seasonal:{percent:rate()}})};
  if(fn==='sales_create_sale'&&args?.p_items?.length){const pct=rate(),promo=applied();args={...args,p_items:args.p_items.map((i,n)=>{const row=promo||saleDraft[n]?._seasonalPriced?{...i}:core.transport(i,pct);if(!n)row._seasonal={percent:pct,priced:true};return row;})};}
  return rpc(fn,args,opts);
 };
 const section=document.createElement('section');section.className='sale-loyalty-box';
 const title=document.createElement('b');title.textContent='Временное повышение цен';
 const text=document.createElement('p');text.textContent='Розница и опт во всех филиалах. Только новые заказы; исходный прайс и сохранённые заказы не меняются. Округление до целого рубля.';
 const toggle=document.createElement('button');toggle.type='button';toggle.className='secondary';toggle.textContent='Повысить цены на 30%';
 const status=document.createElement('div');status.className='status';status.setAttribute('role','status');section.append(title,text,toggle,status);$('salesAdminStatus').before(section);
 function settingView(){section.hidden=!isAdmin;toggle.textContent=enabled?'Отключить повышение на 30%':'Повысить цены на 30%';toggle.setAttribute('aria-pressed',String(enabled));status.textContent=enabled?'Включено во всех филиалах: +30%.':'Выключено. Действуют обычные цены.';}
 const admin=$('salesAdminBtn').onclick;$('salesAdminBtn').onclick=async function(){await admin.apply(this,arguments);settingView();};
 toggle.onclick=async()=>{if(!isAdmin)return;toggle.disabled=true;try{const r=await rpc('sales_set_seasonal_pricing',{p_enabled:!enabled});if(r.error)throw r.error;enabled=!!r.data.enabled;settingView();}catch(e){status.textContent=e.message;}finally{toggle.disabled=false;}};
 settingView();
})();
