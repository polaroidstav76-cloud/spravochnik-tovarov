/* One required choice, committed atomically with the sale (including offline queue). */
(()=>{
 const $=id=>document.getElementById(id);
 const day=()=>new Intl.DateTimeFormat('sv-SE',{timeZone:'Europe/Moscow'}).format(new Date());
 const excluded=name=>(/^(?:офисная|бумага\s+офисная|лист\s+офисный|ксерокс|блокнот)(?:\s|$)/iu.test(String(name||'').trim())||/\(офис\)/iu.test(String(name||'')));
 const always=name=>/(?:^|\s)фнд(?:\s|$)/iu.test(String(name||''))||/^новогодн(?:ий|ие|ые)\s+шар/iu.test(String(name||'').trim());
 const eligible=(date,total,names)=>date>='2026-12-18'&&date<='2026-12-31'&&(names.some(always)||(total>500&&names.some(n=>!excluded(n))));
 window.NewyearPhoto={eligible,excluded};
 function choose(){return new Promise(resolve=>{
  const d=document.createElement('dialog');d.className='newyear-photo-dialog';d.setAttribute('aria-labelledby','newyearPhotoTitle');
  d.innerHTML='<h2 id="newyearPhotoTitle">🎄 Отправь фото Рустаму для создания новогоднего ИИ фото</h2><p>Выбери результат перед оформлением продажи.</p><div class="actions"><button type="button" class="primary" data-answer="ok">ОК</button><button type="button" class="secondary" data-answer="no_photo">Фото для обработки нет</button></div>';
  let answer=null;d.addEventListener('cancel',e=>e.preventDefault());d.addEventListener('close',()=>{d.remove();resolve(answer);});d.querySelectorAll('button').forEach(b=>b.onclick=()=>{answer=b.dataset.answer;d.close();});document.body.append(d);d.showModal();
 });}
 const raw=db.rpc.bind(db);let pending=false;
 db.rpc=async function(fn,args,opts){
  if(fn==='sales_create_sale'&&args?.p_items?.length){
   const gross=saleGrossTotal(),pct=Math.max(0,Math.min(100,Number(args.p_discount_percent)||0));
   const total=Math.round((gross-Math.round(gross*pct)/100-Number(args.p_loyalty_points||0))*100)/100;
   const names=args.p_items.map(i=>salesCatalog.find(c=>Number(c.id)===Number(i.catalog_id))?.name||'');
   if(eligible(day(),total,names)){
    if(pending)return {data:null,error:{message:'Выбери результат в уведомлении.'}};
    pending=true;let answer;try{answer=await choose();}finally{pending=false;}
    if(!answer)return {data:null,error:{message:'Нужно выбрать результат.'}};
    args={...args,p_comment:(args.p_comment||'')+'\n[[NYAI2026:'+answer+(names.some(always)?':any':'')+']]'};
   }
  }
  return raw(fn,args,opts);
 };
})();
