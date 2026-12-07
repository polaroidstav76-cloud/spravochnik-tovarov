(()=>{
 const notice=document.createElement('aside');notice.hidden=true;notice.style.cssText='position:fixed;right:18px;top:20px;max-width:420px;z-index:2147483647;padding:18px;background:#fff4cb;color:#352b08;border:2px solid #dfaa21;border-radius:16px;box-shadow:0 8px 35px #0003';notice.setAttribute('role','alert');document.body.append(notice);
 let busy=false,context='';
 async function poll(){
  const s=typeof salesSession!=='undefined'?salesSession:null,a=typeof staffAccount!=='undefined'?staffAccount:null;
  const key=(a?.user_id||'')+':'+(s?.shiftId||'');if(key!==context){context=key;notice.hidden=true;}
  if(!a){notice.hidden=true;return;}if(busy||document.hidden)return;busy=true;
  try{const r=await db.rpc('print_vpn_reminders',{p_shift_id:s?.shiftId||null});if(r.error||context!==key)return;
   const rows=(r.data||[]).filter(x=>localStorage.getItem('vpn:'+a.user_id+':'+x.id)!=='1');
   if(!rows.length){notice.hidden=true;return;}
   notice.replaceChildren();const title=document.createElement('b');title.textContent='Отправка файлов партнёрам';notice.append(title);
   for(const x of rows){
    const body=document.createElement('p'),direction=x.direction==='dtf'?'ДТФ-печать':'Широкоформатная печать',time=new Date(x.due_at).toLocaleTimeString('ru-RU',{timeZone:'Europe/Moscow',hour:'2-digit',minute:'2-digit'});
    body.textContent=x.kind==='vpn'?'Включите VPN для отправки в '+time+'. Не выключайте его ближайшие 30 минут.':direction+' — отправка в '+time+'. Если есть заказы, срочно загрузите файлы в Telegram-бот перезаказов.'+(x.review_required?' Проверьте все макеты и подтвердите отправку в боте.':'');notice.append(body);
   }
   const ack=document.createElement('button');ack.className='primary';ack.textContent='Понятно';ack.onclick=()=>{for(const x of rows)localStorage.setItem('vpn:'+a.user_id+':'+x.id,'1');notice.hidden=true;};notice.append(ack);notice.hidden=false;
  }catch{}finally{busy=false;}
 }
 setInterval(poll,15000);setTimeout(poll,2000);window.addEventListener('focus',poll);
})();
