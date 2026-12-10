/* Optional shortage warning; checkout stays available. Urgent requests are explicit and server-deduplicated. */
(()=>{
 const $=id=>document.getElementById(id),el=(tag,text,attrs={})=>{const n=document.createElement(tag);if(text!=null)n.textContent=text;for(const[k,v]of Object.entries(attrs))n.setAttribute(k,v);return n;};
 const box=el('section',null,{class:'stock-order-alerts',role:'status'});box.hidden=true;$('saleItems').before(box);let timer,epoch=0,lastKey='',busy=null,busyKey='',feedback='',checkingCheckout=false;
 const rows=()=>saleDraft.map(p=>({catalog_id:Number(p.catalogId),quantity:Number(p.quantity),variant_material_id:p.variantId?Number(p.variantId):null})).filter(p=>p.catalog_id&&p.quantity>0);
 const context=()=>{const c=saleContext||salesSession||{};return {shift_id:c.shiftId||null,person_id:c.personId||null,branch_id:c.branchId||null,producer_branch_id:Number($('saleProducer')?.value)||null,items:rows()};};
 const currentKey=()=>JSON.stringify(context());
 async function call(action,data){let timeout;try{const r=await Promise.race([db.rpc('stock_order_api',{p_action:action,p_data:data}),new Promise((_,reject)=>{timeout=setTimeout(()=>reject(Error('Нет ответа сервера. Проверьте интернет')),8000);})]);if(r.error)throw r.error;return r.data;}finally{clearTimeout(timeout);}}
 function render(result){box.replaceChildren();const shortages=result.shortages||[];box.hidden=!shortages.length&&!feedback;if(feedback)box.append(el('p',feedback));if(!shortages.length)return;box.append(el('strong','Не хватает материалов для заказа'),el('p','Заказ можно оформить. Для недостающего материала добавьте срочную закупку.'));
  for(const s of shortages){const row=el('div',null,{class:'stock-order-shortage'}),info=el('div'),empty=Number(s.available)<=0;info.append(el('b',s.name+(empty?' нет в наличии — срочно нужно заказать.':' недостаточно для заказа.')),el('p','В наличии: '+s.available+' '+s.unit+' · нужно: '+s.required+' · не хватает: '+s.missing),el('small','Склад: '+s.place_name));const add=el('button',s.request_id?'Уже добавлено':'Добавить в закупку',{type:'button',class:'secondary'});add.disabled=!!s.request_id;
   add.onclick=async()=>{if(add.disabled)return;add.disabled=true;const data=context(),key=JSON.stringify(data);try{const r=await call('urgent',{...data,material_id:s.material_id});if(key!==currentKey())return;
    feedback=r.created?'Срочная заявка создана от вашего филиала.'+(r.telegram_queued?' Уведомление для Telegram поставлено в очередь.':' Telegram не настроен — сообщите администратору.') :r.already_added?'Уже добавлено в закупку вашего филиала.':'Остаток изменился — повторно проверяем наличие.';
    lastKey='';await check(true);
   }catch(e){feedback='Не удалось добавить в закупку: '+e.message;box.append(el('p',feedback));add.disabled=false;}};
   row.append(info,add);box.append(row);
  }
 }
 async function check(force=false){if(!$('saleModal').classList.contains('show')||!rows().length){epoch++;lastKey='';feedback='';box.hidden=true;return;}const data=context(),key=JSON.stringify(data);if(!force&&key===lastKey)return;if(busy){if(key===busyKey)return busy;await busy;if(key!==currentKey())return;return check(force);}
  busyKey=key;const seq=++epoch;busy=(async()=>{try{const result=await call('check',data);if(seq!==epoch||key!==currentKey())return;lastKey=key;render(result);}catch(e){if(seq===epoch&&key===currentKey()){lastKey='';box.hidden=false;box.replaceChildren(el('p','Не удалось проверить наличие: '+e.message+'. Заказ можно оформить; остатки проверьте после восстановления связи.'));}}})();try{await busy;}finally{busy=null;}
 }
 function schedule(){clearTimeout(timer);if(currentKey()!==lastKey)timer=setTimeout(()=>check(),250);}
 const renderDraft=window.renderSaleDraft;window.renderSaleDraft=function(){const r=renderDraft.apply(this,arguments);if(!rows().length){epoch++;lastKey='';feedback='';box.hidden=true;}schedule();return r;};
 const total=window.updateSaleTotal;window.updateSaleTotal=function(){const r=total.apply(this,arguments);schedule();return r;};
 $('saleProducer')?.addEventListener('change',()=>{lastKey='';schedule();});
 const save=$('saveSale').onclick;$('saveSale').onclick=async function(){if(checkingCheckout)return;checkingCheckout=true;try{await check(true);return await save.apply(this,arguments);}finally{checkingCheckout=false;}};
 setInterval(()=>{if($('saleModal').classList.contains('show'))check(true);},10000);window.addEventListener('focus',()=>check(true));
})();
