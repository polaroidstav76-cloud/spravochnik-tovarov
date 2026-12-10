(function () {
  const button = document.getElementById('printReordersBtn');
  const modal = document.getElementById('printReordersDialog');
  const frame = modal.querySelector('iframe');
  const chunkSize = 4 * 1024 ** 2;
  const bucket = () => db.storage.from('print-reorders');

  function transientUploadError(error) {
    const status = Number(error?.statusCode ?? error?.status ?? error?.context?.status);
    if (Number.isFinite(status) && status) return [408, 425, 429].includes(status) || status >= 500;
    return error instanceof TypeError || /failed to fetch|network|load failed|timeout|timed out|connection|abort/i.test(String(error?.message || error));
  }

  const wait = milliseconds => new Promise(resolve => setTimeout(resolve, milliseconds));

  function uploadStatus(text) {
    try { frame.contentWindow?.cloudshopPrintUploadStatus?.(text); } catch { /* The parent keeps uploading even if the form has been closed. */ }
  }

  async function uploadChunk(name, blob) {
    const delays = [800, 1600, 3200, 5000];
    for (let attempt = 0; attempt <= delays.length; attempt++) {
      try {
        const uploaded = await bucket().upload(name, blob, {contentType:'application/octet-stream'});
        if (uploaded.error && String(uploaded.error.statusCode) !== '409') throw uploaded.error;
        if (uploaded.error) {
          const previous = result(await bucket().download(name));
          const stored = new Uint8Array(await previous.arrayBuffer());
          const incoming = new Uint8Array(await blob.arrayBuffer());
          if (stored.length !== incoming.length || stored.some((byte, i) => byte !== incoming[i])) {
            throw new Error('Выбранный файл отличается от уже загруженного.');
          }
        }
        uploadStatus('Загрузка продолжается.');
        return;
      } catch (error) {
        if (!transientUploadError(error)) throw error;
        if (attempt === delays.length) {
          throw new Error('Связь с хранилищем прерывается. Уже загруженные части сохранены; нажмите «Продолжить загрузку» в очереди. ' + (error.message || ''));
        }
        uploadStatus('Связь прервалась. Повторяем загрузку части (' + (attempt + 2) + '/5)…');
        await wait(delays[attempt]);
      }
    }
  }

  function result(response) {
    if (response.error) throw new Error(response.error.message);
    return response.data;
  }

  async function branches() {
    const rows = result(await db.from('sales_branches').select('id,name,is_active,is_test,is_workshop').order('name'));
    return rows.filter(branch => branch.is_active !== false && !branch.is_test && !branch.is_workshop);
  }

  window.cloudshopPrintRequest = async function (path, options) {
    const user = result(await db.auth.getUser()).user;
    if (!user) throw new Error('Войдите в Клаудшоп.');
    const table = () => db.from('print_reorders');
    if (path === '/branches') return (await branches()).map(branch => branch.name);
    if (path === '/me') return user.id;
    if (path === '/prepare-dispatch') return result(await db.rpc('prepare_print_dispatch',{p_order:JSON.parse(options.body).id}));
    if (path === '/confirm-dispatch') return result(await db.rpc('confirm_print_dispatch',{p_token:JSON.parse(options.body).token}));
    if (path === '/schedule') return result(await db.rpc('print_schedule_info'));
    if (path === '/admin') return result(await db.rpc('is_admin'));
    if (path === '/settings') {
      if (!options) return result(await db.from('print_dispatch_settings').select('*'));
      const settings = JSON.parse(options.body);
      return result(await db.from('print_dispatch_settings').upsert({...settings, changed_at:new Date().toISOString()}));
    }
    if (!options && path === '') return result(await db.rpc('search_print_queue',{p_query:'',p_limit:100}));
    if (path === '/search') {
      const query=JSON.parse(options.body);return result(await db.rpc('search_print_queue',{p_query:query.query??'',p_before:query.before??null,p_before_id:query.before_id??null,p_limit:100}));
    }
    if (path === '') {
      const draft = JSON.parse(options.body);
      const branch = (await branches()).find(item => item.name === draft.branch);
      if (!branch) throw new Error('Выберите действующий филиал.');
      const saved = result(await db.rpc('create_print_reorder', {
        p_id:draft.id, p_branch_id:branch.id, p_direction:draft.direction, p_files:draft.files,
        p_sides:draft.direction === 'business' ? draft.sides : null,
        p_quantity:draft.direction === 'business' ? draft.quantity : null,
      }));
      return {id:draft.id,state:saved};
    }
    const match = /^\/([a-f0-9]{32})\/(finish|cancel|copies|dispatch|preview|approve-dtf|edit|resume|replace|retry|received|not_received|artifact|file\/\d+)$/.exec(path);
    if (!match) throw new Error('Действие недоступно.');
    const [, id, action] = match;
    if (['edit','resume','replace','retry','received','not_received'].includes(action)) {
      const body=JSON.parse(options.body);
      return result(await db.rpc('print_reorder_action',{p_order:id,p_action:action,p_revision:body.revision??null,p_payload:body}));
    }
    if (action === 'artifact') {
      const body=JSON.parse(options.body);
      const row=result(await db.from('print_dispatch_jobs').select('artifact').eq('order_id',id).single());
      const file=row.artifact?.[body.kind];
      if(!file || !Number.isInteger(body.part) || body.part<0 || body.part>=file.parts)throw Error('Файл недоступен.');
      return result(await db.storage.from('print-artifacts').download(file.path+'/'+body.part));
    }
    if (action === 'dispatch') return result(await db.rpc('queue_print_dispatch',{p_order:id}));
    if (action === 'approve-dtf') {const body=JSON.parse(options.body);return result(await db.rpc('print_reorder_action',{p_order:id,p_action:'approve',p_revision:body.revision??null,p_payload:{}}));}
    if (action === 'preview') {
      const row = result(await db.from('print_dispatch_jobs').select('dtf_preview').eq('order_id',id).in('state',['review','editing']).single());
      return row.dtf_preview;
    }
    if (action.startsWith('file/')) {
      const offset = Number(options.headers['Upload-Offset']);
      const index = Number(action.split('/')[1]);
      if (!Number.isSafeInteger(offset) || offset < 0 || offset % chunkSize !== 0) throw new Error('Недопустимая часть файла.');
      const name = user.id + '/' + id + '/' + index + '/' + offset;
      await uploadChunk(name, options.body);
      return {offset:offset + options.body.size};
    }
    const body = JSON.parse(options.body);
    return result(await db.rpc('update_print_reorder', {
      p_id:id, p_action:action, p_index:body.index ?? null, p_copies:body.copies ?? null,
    }));
  };

  window.cloudshopPrintNotice = function (title, text, failed = false) {
    document.getElementById('printUploadNotice')?.remove();
    const notice=document.createElement('aside');notice.id='printUploadNotice';notice.className='pb-toast';notice.setAttribute('role',failed?'alert':'status');
    const heading=document.createElement('strong');heading.textContent=title;notice.append(heading);
    const detail=document.createElement('p');detail.textContent=text;notice.append(detail);
    const open=document.createElement('button');open.type='button';open.textContent='Открыть перезаказы';open.onclick=()=>{notice.remove();button.click();};notice.append(open);
    const close=document.createElement('button');close.type='button';close.textContent='Закрыть';close.onclick=()=>notice.remove();notice.append(close);document.body.append(notice);
    if ('Notification' in window && Notification.permission === 'granted') {
      const notification=new Notification(title,{body:text,tag:'cloudshop-print-upload',requireInteraction:failed});
      notification.onclick=()=>{window.focus();button.click();notification.close();};
    }
  };
  window.cloudshopPrintEnableNotifications = async function () {
    if ('Notification' in window && Notification.permission === 'default') {
      try { await Notification.requestPermission(); } catch { /* In-page alerts remain available. */ }
    }
  };
  const pendingUploads=new Map();
  const pendingDelivery=new Map();
  window.cloudshopPrintTrack = function (id, filename) { pendingUploads.set(id,filename); };
  async function checkUploads(){
    if(!pendingUploads.size&&!pendingDelivery.size)return;
    try{
      const rows=pendingUploads.size?result(await db.from('print_reorders').select('id,state,validation_problem').in('id',[...pendingUploads.keys()])):[];
      for(const row of rows){
        if(!['ready','rejected','cancelled'].includes(row.state))continue;
        const filename=pendingUploads.get(row.id);pendingUploads.delete(row.id);
        const failed=row.state!=='ready';
        window.cloudshopPrintNotice(failed?'Файл не прошёл проверку':'Файл загружен успешно',failed?(row.validation_problem||filename+': загрузка отменена.'):filename+' — файл проверен и добавлен в очередь. Повторный заказ: '+row.id.slice(0,8),failed);
        if(!failed)pendingDelivery.set(row.id,filename);
      }
      if(pendingDelivery.size){
        const jobs=result(await db.from('print_dispatch_jobs').select('order_id,state,problem,print_reorders!inner(direction)').in('order_id',[...pendingDelivery.keys()]));
        for(const job of jobs){
          if(!['sent','failed','uncertain'].includes(job.state))continue;
          const filename=pendingDelivery.get(job.order_id);pendingDelivery.delete(job.order_id);
          const sent=job.state==='sent';window.cloudshopPrintNotice(sent?'Письмо отправилось партнёру':'Не удалось отправить письмо партнёру',sent?filename+' · Перезаказ №'+job.order_id.slice(0,8):job.problem||filename+' · проверьте статус отправки',!sent);
        }
      }
    }catch{/* Continue polling; the uploader shows its own immediate result. */}
  }
  setInterval(checkUploads,5000);
  let observedSent=null;
  async function checkSentMail(){
    try{
      const rows=result(await db.from('print_dispatch_jobs').select('order_id,sent_at,print_reorders!inner(direction)').eq('state','sent').order('sent_at',{ascending:false}).limit(30));
      const current=new Set(rows.map(row=>row.order_id));
      if(observedSent){
        for(const row of rows)if(!observedSent.has(row.order_id)&&row.sent_at&&Date.now()-Date.parse(row.sent_at)<10*60*1000){
          window.cloudshopPrintNotice('Письмо отправилось партнёру','Перезаказ №'+row.order_id.slice(0,8)+' · '+row.print_reorders.direction);
        }
      }
      observedSent=current;
    }catch{/* The queue retains the authoritative delivery status. */}
  }
  setTimeout(checkSentMail,2500);setInterval(checkSentMail,15000);

  const announced=new Set();
  async function notifyProblems(){
    const account=typeof staffAccount==='undefined'?null:staffAccount;
    if(!account){document.getElementById('printDispatchProblem')?.remove();announced.clear();return;}
    if(account.role!=='admin')return;
    try{
      const rows=result(await db.from('print_dispatch_jobs').select('order_id,state,problem,revision,attempts,print_reorders!inner(state)').in('state',['failed','uncertain']).in('print_reorders.state',['ready','validating']).limit(30));
      const fresh=rows.filter(row=>!announced.has(account.user_id+':'+row.order_id+':'+row.state+':'+row.revision+':'+row.attempts));
      if(!fresh.length)return;
      for(const row of fresh)announced.add(account.user_id+':'+row.order_id+':'+row.state+':'+row.revision+':'+row.attempts);
      document.getElementById('printDispatchProblem')?.remove();
      const notice=document.createElement('aside');notice.id='printDispatchProblem';notice.className='pb-toast';notice.setAttribute('role','alert');
      const title=document.createElement('strong');title.textContent='Перезаказы: требуется внимание владельца';notice.append(title);
      for(const row of fresh){const line=document.createElement('p');line.textContent=row.order_id.slice(0,8)+' · '+(row.problem||row.state);notice.append(line);}
      const open=document.createElement('button');open.textContent='Открыть перезаказы';open.onclick=()=>{notice.remove();button.click();};
      const close=document.createElement('button');close.textContent='Закрыть';close.onclick=()=>notice.remove();notice.append(open,close);document.body.append(notice);
    }catch{/* Existing error panel remains authoritative during a network failure. */}
  }
  setTimeout(notifyProblems,2000);setInterval(()=>{if(!document.hidden)notifyProblems();},30000);
  button.addEventListener('click', async () => {
    try {
      const allowed = result(await db.rpc('is_staff'));
      if (!allowed) throw new Error('Войдите в Клаудшоп как сотрудник.');
      if (!frame.src) frame.src = './print-reorders.html?v=dtf-upload-retry-20261211';
      modal.showModal();
    } catch (error) {
      alert(error.message);
    }
  });
  // Keep the iframe alive when the dialog closes; an in-flight chunk upload must continue.
})();
