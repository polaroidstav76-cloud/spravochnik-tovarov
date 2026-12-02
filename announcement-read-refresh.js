/* Keep administrator read receipts current while the announcement list is open. */
(()=>{
 const root=document.getElementById('annAdminList');if(!root)return;
 const status=document.createElement('div');status.className='status';status.setAttribute('role','status');root.before(status);
 const button=document.createElement('button');button.type='button';button.className='secondary small';button.textContent='Обновить прочтения';root.before(button);
 const original=renderAnnAdmin;let running=null;
 renderAnnAdmin=function(){if(running)return running;button.disabled=true;running=(async()=>{try{await original.apply(this,arguments);status.textContent='Прочтения обновлены: '+new Date().toLocaleTimeString('ru-RU');}catch(e){status.textContent='Не удалось обновить прочтения: '+e.message;}finally{button.disabled=false;running=null;}})();return running;};
 function refresh(){if(isAdmin&&!document.hidden&&document.getElementById('annAdminModal')?.classList.contains('show'))return renderAnnAdmin();}
 button.onclick=()=>renderAnnAdmin();setInterval(refresh,10000);window.addEventListener('focus',refresh);document.addEventListener('visibilitychange',refresh);
})();
