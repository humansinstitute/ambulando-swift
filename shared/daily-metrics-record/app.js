(() => {
  const M = globalThis.DailyTrackerModel, $ = id => document.getElementById(id);
  let model = M.empty(), base = '', dirty = false, busy = false, canWrite = false, mode = 'checkin', sequence = 0;
  let pending = null, invalidNumber = false, reloadConfirmed = false, generation = 0, sentGeneration = 0, retryValue = null, saveTimer;
  const numberDrafts = new Map();
  const hasNumberDrafts=()=>numberDrafts.size>0;
  const session = window.nappletSession;
  const send = (operation, extra = {}) => {
    const requestId = `tracker_${++sequence}`;
    parent.postMessage({type:'wingman-napplet-data',version:1,session,requestId,operation,...extra},'*');
    return requestId;
  };
  const notice = (message, error = false) => { $('status').textContent = message; $('status').className = error ? 'error' : ''; };
  const mark = () => { generation++; clearTimeout(saveTimer); saveTimer=setTimeout(record,450); reloadConfirmed=false;$('reload').textContent='Reload saved';dirty = true; send('dirty',{dirty:true}); $('save').disabled = !canWrite || invalidNumber || hasNumberDrafts(); notice('Waiting to record…'); };
  const el = (tag, text, parentNode, attributes = {}) => {
    const node = document.createElement(tag); if (text !== undefined) node.textContent = text;
    for (const [k,v] of Object.entries(attributes)) node.setAttribute(k,v);
    parentNode.append(node); return node;
  };
  const button = (label, parentNode, action, attrs = {}) => { const b = el('button',label,parentNode,{type:'button',...attrs}); b.disabled = !canWrite; b.onclick = action; return b; };
  function setAnswer(id, value) {
    const date = $('date').value; if (!M.validDate(date)) return;
    const values = model.days[date] ||= {};
    if (value === undefined) delete values[id]; else values[id] = value;
    if (!Object.keys(values).length) delete model.days[date]; mark(); record();
  }
  function render() {
    const root = $('content'); root.replaceChildren();
    for (const tab of ['checkin','manage','history']) $(tab).setAttribute('aria-pressed',String(mode===tab));
    $('save').disabled = !dirty || !canWrite || invalidNumber || hasNumberDrafts();
    for (const tab of ['checkin','manage','history']) $(tab).disabled = invalidNumber || hasNumberDrafts();
    for (const id of ['date','today','previous','next']) $(id).disabled = invalidNumber || hasNumberDrafts();
    $('reload').disabled = false;
    if (mode === 'history') {
      el('h2','Saved days and current edits',root);
      const list = el('div',undefined,root,{id:'history-list'});
      for (const date of Object.keys(model.days).sort().reverse()) {
        const b = el('button',`${date} · ${Object.keys(model.days[date]).length} answered`,list,{type:'button','data-date':date});
        b.onclick = () => { $('date').value=date; mode='checkin';render(); };
      }
      if (!Object.keys(model.days).length) el('p','No entries yet. Start with today or choose an earlier day.',root);
      return;
    }
    if (mode === 'manage') {
      el('h2','Your metrics',root);
      el('p','Rename or reorder any metric. Archive a metric to keep its history.',root,{class:'subtle'});
      model.metrics.forEach((m,index) => {
        const card = el('div',undefined,root,{class:`metric${m.archived?' archived':''}`,'data-definition':m.id});
        const fields = el('div',undefined,card,{class:'edit-fields'});
        const label = el('label','Label',fields), input = el('input',undefined,label,{value:m.label,maxlength:'120'});
        input.disabled = !canWrite; input.oninput = () => { model.metrics.find(x=>x.id===m.id).label=input.value;mark(); };
        const units = el('label','Units (optional)',fields), unit = el('input',undefined,units,{value:m.unit,maxlength:'24'});
        unit.disabled = !canWrite || m.type!=='number'; unit.oninput=()=>{model.metrics.find(x=>x.id===m.id).unit=unit.value;mark();};
        el('p',m.type==='boolean'?'Yes / No':'Number',fields,{class:'subtle'});
        const row=el('div',undefined,card,{class:'row'});
        const up=button('↑ Move up',row,()=>{[model.metrics[index-1],model.metrics[index]]=[model.metrics[index],model.metrics[index-1]];mark();render();});up.disabled ||= index===0;
        const down=button('↓ Move down',row,()=>{[model.metrics[index+1],model.metrics[index]]=[model.metrics[index],model.metrics[index+1]];mark();render();});down.disabled ||= index===model.metrics.length-1;
        button(m.archived?'Restore':'Archive',row,()=>{const metric=model.metrics.find(x=>x.id===m.id);metric.archived=!metric.archived;mark();render();});
      });
      const add=el('div',undefined,root,{class:'metric add-metric'});el('h2','Add a metric',add);
      const label=el('label','Metric label',add), input=el('input',undefined,label,{maxlength:'120',placeholder:'For example, ate well'});
      const typeLabel=el('label','Answer type',add), select=el('select',undefined,typeLabel);
      el('option','Yes / No',select,{value:'boolean'});el('option','Number',select,{value:'number'});
      button('Add metric',add,()=>{if(!input.value.trim()){input.focus();return;}if(model.metrics.length>=200){notice('A tracker supports up to 200 metrics.',true);return;}model.metrics.push({id:M.uuid(),label:input.value.trim(),type:select.value,unit:'',archived:false});mark();render();});
      return;
    }
    const date=$('date').value, values=model.days[date]||{};
    const visible=model.metrics.filter(m=>!m.archived || Object.hasOwn(values,m.id));
    if(!visible.length) {el('p','Define the things you want to check each day.',root);button('Define metrics',root,()=>{mode='manage';render();});}
    for(const m of visible)createCard(m,root,values);
  }
  function createCard(m,root,values){
      const card=el('div',undefined,root,{class:'metric','data-metric':m.id});el('h2',`${m.label}${m.unit?' · '+m.unit:''}${m.archived?' (archived)':''}`,card);
      if(m.type==='boolean'){
        const row=el('div',undefined,card,{class:'answers',role:'group','aria-label':m.label});
        for(const [label,value] of [['Yes',true],['No',false],['Unanswered',undefined]])button(label,row,()=>{setAnswer(m.id,value);for(const b of row.children)b.setAttribute('aria-pressed',String(b.textContent===label));},{class:value===undefined?'clear':'','aria-pressed':String(value===undefined?!Object.hasOwn(values,m.id):values[m.id]===value)});
      }else{
        const label=el('label',m.unit?`Value (${m.unit})`:'Value',card), input=el('input',undefined,label,{type:'number',inputmode:'decimal',step:'any',placeholder:'Unanswered',value:Object.hasOwn(values,m.id)?String(values[m.id]):''});
        input.disabled=!canWrite;
        input.oninput=()=>{numberDrafts.set(m.id,{value:input.value,bad:input.validity.badInput});invalidNumber=[...numberDrafts.values()].some(d=>d.bad);for(const id of ['checkin','manage','history','date','today','previous','next'])$(id).disabled=true;send('dirty',{dirty:true});notice(invalidNumber?'Enter a valid number.':'Press Record to save this value.',invalidNumber);};
        button('Record',card,()=>{if(input.validity.badInput||!input.checkValidity()){notice('Enter a valid number.',true);return;}const value=input.value===''?undefined:Number(input.value);if(value!==undefined&&!Number.isFinite(value))return;numberDrafts.delete(m.id);invalidNumber=[...numberDrafts.values()].some(d=>d.bad);for(const id of ['checkin','manage','history','date','today','previous','next'])$(id).disabled=hasNumberDrafts();setAnswer(m.id,value);},{class:'number-record'});
        button('Clear answer',card,()=>{numberDrafts.delete(m.id);invalidNumber=[...numberDrafts.values()].some(d=>d.bad);input.value='';setAnswer(m.id,undefined);for(const id of ['checkin','manage','history','date','today','previous','next'])$(id).disabled=hasNumberDrafts();},{class:'number-clear'});
      }
    return card;
  }
  function requestRead(){if(busy)return;if((dirty||hasNumberDrafts())&&!reloadConfirmed){reloadConfirmed=true;$('reload').textContent='Discard edits and reload';notice('Reloading will discard your unsaved edits. Click Discard edits and reload to continue.',true);return;}reloadConfirmed=false;$('reload').textContent='Reload saved';retryValue=null;busy=true;pending=send('read',{binding:'tracker',discardDraft:dirty||hasNumberDrafts()});notice('Loading private tracker…');}
  $('date').value=M.localDate();$('date').onchange=()=>{if(!M.validDate($('date').value)){$('date').value=M.localDate();}render();};
  for(const [id,offset] of [['previous',-1],['next',1]])$(id).onclick=()=>{const d=new Date($('date').value+'T12:00:00');d.setDate(d.getDate()+offset);const next=M.localDate(d);if(M.validDate(next)){$('date').value=next;render();}};
  $('today').onclick=()=>{$('date').value=M.localDate();render();};
  for(const tab of ['checkin','manage','history'])$(tab).onclick=()=>{mode=tab;render();};
  $('reload').onclick=requestRead;
  function record(){
    clearTimeout(saveTimer);
    if(busy||!canWrite||!dirty)return;
    try{M.validate(model);}catch{notice('Check metric labels before recording.',true);return;}
    busy=true;
    if(!retryValue){retryValue=structuredClone(model);sentGeneration=generation;}
    pending=send('save',{binding:'tracker',baseVersionId:base,value:retryValue});
    $('save').disabled=true;notice('Recording in NStack…');
  }
  $('save').onclick=record;
  function overlay(base,local,remote){
    const result=structuredClone(remote), same=(a,b)=>JSON.stringify(a)===JSON.stringify(b);
    const old=new Map(base.metrics.map(m=>[m.id,m])), latest=new Map(result.metrics.map(m=>[m.id,m]));
    for(const m of local.metrics){const b=old.get(m.id);if(!b){if(!latest.has(m.id))result.metrics.push(m);continue;}const r=latest.get(m.id);if(r)for(const key of ['label','unit','archived','type'])if(!same(b[key],m[key]))r[key]=m[key];}
    if(!same(base.metrics.map(m=>m.id),local.metrics.map(m=>m.id)))result.metrics=[...local.metrics.map(m=>latest.get(m.id)||m),...result.metrics.filter(m=>!local.metrics.some(l=>l.id===m.id))];
    for(const date of new Set([...Object.keys(base.days),...Object.keys(local.days)])){
      for(const id of new Set([...Object.keys(base.days[date]||{}),...Object.keys(local.days[date]||{})])){
        if(!same(base.days[date]?.[id],local.days[date]?.[id])){const values=result.days[date]||={};if(Object.hasOwn(local.days[date]||{},id))values[id]=local.days[date][id];else delete values[id];if(!Object.keys(values).length)delete result.days[date];}
      }
    }
    return M.validate(result);
  }
  function refreshVisible(){
    const values=model.days[$('date').value]||{};
    if(mode==='checkin'){
      const root=$('content'), visible=model.metrics.filter(m=>!m.archived||Object.hasOwn(values,m.id));
      for(const card of [...root.children])if(!visible.some(m=>m.id===card.dataset.metric))card.remove();
      visible.forEach((m,index)=>{let card=[...root.children].find(c=>c.dataset.metric===m.id);if(!card)card=createCard(m,root,values);if(root.children[index]!==card)root.insertBefore(card,root.children[index]||null);});
    }
    if(mode==='manage')for(const card of document.querySelectorAll('[data-definition]')){const m=model.metrics.find(m=>m.id===card.dataset.definition);if(m){const inputs=card.querySelectorAll('input');if(inputs[0]!==document.activeElement)inputs[0].value=m.label;if(inputs[1]!==document.activeElement)inputs[1].value=m.unit;}}
    if(mode==='history'){
      const list=$('history-list');if(list){const dates=Object.keys(model.days).sort().reverse();for(const b of [...list.children])if(!dates.includes(b.dataset.date))b.remove();dates.forEach((date,index)=>{let b=[...list.children].find(b=>b.dataset.date===date);if(!b){b=el('button','',list,{type:'button','data-date':date});b.onclick=()=>{$('date').value=date;mode='checkin';render();};}b.textContent=`${date} · ${Object.keys(model.days[date]).length} answered`;if(list.children[index]!==b)list.insertBefore(b,list.children[index]||null);});}
    }
    for(const card of document.querySelectorAll('[data-metric]')){
      const m=model.metrics.find(m=>m.id===card.dataset.metric);if(!m)continue;
      card.querySelector('h2').textContent=`${m.label}${m.unit?' · '+m.unit:''}${m.archived?' (archived)':''}`;
      if(m.type==='boolean')for(const b of card.querySelectorAll('button'))b.setAttribute('aria-pressed',String(b.textContent==='Unanswered'?!Object.hasOwn(values,m.id):values[m.id]===(b.textContent==='Yes')));
      else {const input=card.querySelector('input');if(!numberDrafts.has(m.id)&&document.activeElement!==input)input.value=Object.hasOwn(values,m.id)?String(values[m.id]):'';}
    }
  }
  addEventListener('message',event=>{
    const r=event.data;if(event.source!==parent||!r||r.type!=='wingman-napplet-result'||r.version!==1||r.session!==session||(r.requestId!==pending&&r.requestId!=='tracker_update'))return;
    const update=r.requestId==='tracker_update';if(update&&(dirty||busy||hasNumberDrafts()))return;
    const wasRead=!retryValue;busy=false;pending=null;
    if(r.status==='ready'){
      try{
        const confirmed=M.validate(r.value);if(r.privacy!=='self-channel'||typeof r.baseVersionId!=='string')throw Error();
        base=r.baseVersionId;canWrite=r.canWrite===true;$('save').onclick=record;
        if(wasRead||generation===sentGeneration){model=confirmed;dirty=false;}else{model=overlay(retryValue,model,confirmed);} // Slow acknowledgement never overwrites newer edits.
        retryValue=null;send('dirty',{dirty:dirty||hasNumberDrafts()});$('controls').hidden=false;
        if(wasRead&&!update){numberDrafts.clear();invalidNumber=false;send('dirty',{dirty:false});render();}else refreshVisible();
        notice(dirty||hasNumberDrafts()?'More edits waiting to record…':canWrite?'Saved in NStack · private database':'Private tracker · read only');
        $('save').hidden=!dirty;$('save').disabled=!dirty||hasNumberDrafts();
        if(r.needsRetry){dirty=true;retryValue=structuredClone(model);sentGeneration=generation;send('dirty',{dirty:true});$('save').hidden=false;$('save').disabled=false;notice('Recovered an unconfirmed recording. Retry recording or review before Reload saved.',true);}
        else if(dirty)record();
        else if(r.restoredLocal)notice('Saved on this device · checking NStack…');
      }catch{canWrite=false;notice('The host did not confirm a valid private tracker.',true);}
    }else{
      $('controls').hidden=false;$('save').hidden=false;$('save').disabled=false;dirty=true;send('dirty',{dirty:true});
      if(!canWrite)$('save').onclick=()=>{reloadConfirmed=false;requestRead();};
      notice(r.code==='conflict'?'Another device changed the same data. Your draft is retained. Reload saved discards it after confirmation.':'Recording could not be confirmed. Your draft is retained. Retry recording when connected.',true);
    }
  });
  if(session)requestRead();
})();
