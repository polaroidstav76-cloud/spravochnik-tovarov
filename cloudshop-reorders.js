(function () {
  const button = document.getElementById('printReordersBtn');
  const modal = document.getElementById('printReordersDialog');
  const frame = modal.querySelector('iframe');
  const chunkSize = 4 * 1024 ** 2;
  const bucket = () => db.storage.from('print-reorders');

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
    if (path === '/admin') return result(await db.rpc('is_admin'));
    if (path === '/settings') {
      if (!options) return result(await db.from('print_dispatch_settings').select('*'));
      const settings = JSON.parse(options.body);
      return result(await db.from('print_dispatch_settings').upsert({...settings, changed_at:new Date().toISOString()}));
    }
    if (!options && path === '') {
      return result(await table().select('id,branch,direction,files,sides,quantity,state,print_dispatch_jobs(state,problem,sent_at,phase,progress,attempts,next_at)').order('created', {ascending:false}).limit(100));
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
    const match = /^\/([a-f0-9]{32})\/(finish|cancel|copies|dispatch|preview|approve-dtf|file\/\d+)$/.exec(path);
    if (!match) throw new Error('Действие недоступно.');
    const [, id, action] = match;
    if (action === 'dispatch') return result(await db.rpc('queue_print_dispatch',{p_order:id}));
    if (action === 'approve-dtf') return result(await db.rpc('approve_print_dtf',{p_order:id}));
    if (action === 'preview') {
      const row = result(await db.from('print_dispatch_jobs').select('dtf_preview').eq('order_id',id).eq('state','review').single());
      return row.dtf_preview;
    }
    if (action.startsWith('file/')) {
      const offset = Number(options.headers['Upload-Offset']);
      const index = Number(action.split('/')[1]);
      if (!Number.isSafeInteger(offset) || offset < 0 || offset % chunkSize !== 0) throw new Error('Недопустимая часть файла.');
      const name = user.id + '/' + id + '/' + index + '/' + offset;
      const uploaded = await bucket().upload(name, options.body, {contentType:'application/octet-stream'});
      if (uploaded.error) {
        if (String(uploaded.error.statusCode) !== '409') throw new Error(uploaded.error.message);
        const previous = result(await bucket().download(name));
        const stored = new Uint8Array(await previous.arrayBuffer());
        const incoming = new Uint8Array(await options.body.arrayBuffer());
        if (stored.length !== incoming.length || stored.some((byte, i) => byte !== incoming[i])) {
          throw new Error('Выбранный файл отличается от уже загруженного.');
        }
      }
      return {offset:offset + options.body.size};
    }
    const body = JSON.parse(options.body);
    return result(await db.rpc('update_print_reorder', {
      p_id:id, p_action:action, p_index:body.index ?? null, p_copies:body.copies ?? null,
    }));
  };

  button.addEventListener('click', async () => {
    try {
      const allowed = result(await db.rpc('is_staff'));
      if (!allowed) throw new Error('Войдите в Клаудшоп как сотрудник.');
      frame.src = './print-reorders.html';
      modal.showModal();
    } catch (error) {
      alert(error.message);
    }
  });
  modal.addEventListener('close', () => frame.removeAttribute('src'));
})();
