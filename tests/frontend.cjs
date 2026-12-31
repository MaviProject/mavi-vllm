const {JSDOM}=require('jsdom');
const fs=require('fs'),path=require('path'),assert=require('node:assert/strict');
const root=path.join(__dirname,'..');
const html=fs.readFileSync(path.join(root,'static/index.html'),'utf8');
const i18nCode=fs.readFileSync(path.join(root,'static/i18n.js'),'utf8');
const code=fs.readFileSync(path.join(root,'static/app.js'),'utf8');
const pageUrl=process.env.MAVI_TEST_PAGE_URL||'http://192.0.2.10:20204/';
const expectedApi=new URL('/v1',pageUrl);expectedApi.protocol='http:';expectedApi.port='80';
assert(!html.includes('192.0.2.10')&&!/\b\d{1,3}(?:\.\d{1,3}){3}\b/.test(html),'HTML must not hardcode an IP address');

// Verify automatic browser locale detection across en-US, zh-CN, and zh-TW
for(const [langs,expected] of [[['en-US','en'],'en'],[['zh-CN','zh'],'zh-CN'],[['zh-TW','zh-Hant'],'zh-TW'],[['fr-FR'],'en']]){
  const d=new JSDOM(html,{url:pageUrl,runScripts:'outside-only'});
  Object.defineProperty(d.window.navigator,'languages',{value:langs,configurable:true});
  Object.defineProperty(d.window.navigator,'language',{value:langs[0],configurable:true});
  d.window.eval(i18nCode);
  assert.equal(d.window.MAVI_I18N.getLang(),expected,`Expected ${expected} for ${langs}`);
  d.window.close();
}

const dom=new JSDOM(html,{url:pageUrl,runScripts:'outside-only'});
const w=dom.window;
Object.defineProperty(w.navigator,'languages',{value:['en-US','en'],configurable:true});
Object.defineProperty(w.navigator,'language',{value:'en-US',configurable:true});
w.setInterval=()=>0;w.HTMLDialogElement.prototype.showModal=function(){this.open=true};w.HTMLDialogElement.prototype.close=function(){this.open=false};
let logged=false;const calls=[];
const config={served_model_name:'liuxing',concurrency:1,context_length:8192,thinking_enabled:false,autostart_inference:true};
const overview={config,applied:{concurrency:1,context_length:8192},gateway_port:80,engine_backend:'vllm',capacity_tier:'nvidia-24g',hostname:'mavi-test-host',runtime:{state:'running',hardware:{gpu_name:'NVIDIA GeForce RTX 4090',compute_cap:'8.9',gpu_arch:'Ada Lovelace (SM 8.9)',gpu_total:24564,gpu_used:23000,gpu_util:12,gpu_temp:43,gpu_power:50,ram_used:8,ram_total:62,cpu:12},mtp_acceptance:.9},totals:{requests:4,success:4,errors:0,output_tokens:100,input_tokens:40,today:4,latency_ms:600,p95_ms:800,ttft_ms:50},keys:[{id:'test',name:'<test>',tail:'abcd',enabled:1,requests:2,created:1}],recent:[],history:[]};
w.fetch=async(url,options={})=>{calls.push({url,options});let data={};let status=200;if(url==='/api/session'){status=logged?200:401;data=logged?{csrf:'csrf-test',username:'admin'}:{detail:'login'}}else if(url==='/api/login'){logged=true;data={csrf:'csrf-test',username:'admin'}}else if(url==='/api/overview')data=overview;else if(url==='/api/recommendations')data={calibration:{kv_tokens:35659},profiles:[{concurrency:1,context_length:24576,max_context:24576},{concurrency:2,context_length:12288,max_context:12288},{concurrency:4,context_length:5120,max_context:6144},{concurrency:8,context_length:1024,max_context:1024}]};else if(url==='/api/logs')data={text:'example log',audit:[]};else if(url==='/api/settings'){Object.assign(config,JSON.parse(options.body));data={ok:true}}else if(url==='/api/control/stop'){overview.runtime.state='stopping';data={ok:true}};return {ok:status<400,status,json:async()=>data}};
const baseFetch=w.fetch;w.TextDecoder=TextDecoder;
w.fetch=async(url,options={})=>{
  if(url==='/api/recommendations'){
    const response=await baseFetch(url,options),data=await response.json();
    return {...response,json:async()=>({...data,custom_profiles:[...data.profiles,{concurrency:3,context_length:8192,max_context:8192,estimated:true},{concurrency:5,context_length:3072,max_context:4096,estimated:true},{concurrency:6,context_length:2048,max_context:2730,estimated:true},{concurrency:7,context_length:1024,max_context:1755,estimated:true}]})};
  }
  if(url!=='/api/playground')return baseFetch(url,options);
  calls.push({url,options});
  const events='data: '+JSON.stringify({choices:[{delta:{content:'42'}}],usage:{prompt_tokens:20,completion_tokens:1}})+'\n\ndata: [DONE]\n\n';
  return {ok:true,status:200,body:{getReader(){let read=false;return {read:async()=>read?{done:true}:(read=true,{done:false,value:new TextEncoder().encode(events)})}}}};
};
const tick=()=>new Promise(r=>setImmediate(r));
(async()=>{
  w.eval(i18nCode+'\n'+code+'\nwindow.testRefresh=refresh;');await tick();
  assert.equal(w.document.documentElement.lang,'en');
  assert.equal(w.document.querySelector('#login-screen').hidden,false);
  assert.equal(w.document.querySelector('[data-i18n="login_title"]').textContent,'Sign In');
  w.document.querySelector('#password').value='test-password';
  w.document.querySelector('#login-form').dispatchEvent(new w.Event('submit',{bubbles:true,cancelable:true}));
  await tick();await tick();
  assert.equal(w.document.querySelector('#workspace').hidden,false);
  assert.equal(w.document.querySelector('#model-display-name').textContent,'liuxing');
  assert.equal(w.document.querySelector('#stat-requests').textContent,'4');
  assert.equal(w.document.querySelector('#endpoint-text').textContent,expectedApi.href);
  assert.equal(w.document.querySelector('#keys-endpoint').textContent,expectedApi.href);
  w.document.querySelector('#docs-button').click();
  assert.ok(w.document.querySelector('#modal-body').textContent.includes(expectedApi.href));
  assert.match(w.document.querySelector('#modal-body').textContent,/model="liuxing"/);
  w.document.querySelector('#modal-close').click();
  for(const selector of ['#copy-endpoint','#copy-api-url']){
    w.document.querySelector(selector).click();await tick();
    assert.ok(w.document.querySelector('#modal-body').textContent.includes(expectedApi.href));
    w.document.querySelector('#modal-close').click();
  }
  assert.ok(calls.every(c=>c.url.startsWith('/api/')));

  // Settings tab (English)
  w.document.querySelector('[data-tab=settings]').click();await tick();
  w.document.querySelector('[data-concurrency="2"]').click();
  assert.equal(w.document.querySelector('#context-length').value,'12288');
  assert.match(w.document.querySelector('#recommendation-note').textContent,/Concurrency 2/);
  assert.match(w.document.querySelector('#save-settings').textContent,/Save & Apply/);
  const custom=w.document.querySelector('#custom-concurrency'),context=w.document.querySelector('#context-length');
  custom.value='3';custom.dispatchEvent(new w.Event('input'));
  assert.equal(context.value,'8192');
  assert.match(w.document.querySelector('#recommendation-note').textContent,/Estimated from neighboring tiers/);
  context.value='5001';context.dispatchEvent(new w.Event('input'));
  w.document.querySelector('#settings-form').dispatchEvent(new w.Event('submit',{cancelable:true}));
  assert.match(w.document.querySelector('#modal-title').textContent,/reload/i);
  Array.from(w.document.querySelectorAll('#modal-actions button')).find(b=>b.textContent==='Confirm').click();
  await tick();await tick();
  const customSave=calls.filter(c=>c.url==='/api/settings');
  assert.equal(customSave.length,1);
  assert.equal(JSON.parse(customSave[0].options.body).concurrency,3);
  assert.equal(JSON.parse(customSave[0].options.body).context_length,5001);
  assert.equal(context.value,'5001');
  assert.match(w.document.querySelector('#context-pill').textContent,/5,001 tokens/);
  for(const invalid of ['8193','5001.5']){
    context.value=invalid;
    w.document.querySelector('#settings-form').dispatchEvent(new w.Event('submit',{cancelable:true}));
    assert.equal(calls.filter(c=>c.url==='/api/settings').length,1);
  }
  context.value='5001';custom.value='3.5';
  w.document.querySelector('#settings-form').dispatchEvent(new w.Event('submit',{cancelable:true}));
  assert.equal(calls.filter(c=>c.url==='/api/settings').length,1);
  custom.value='3';

  // Keys tab
  w.document.querySelector('[data-tab=keys]').click();await tick();
  assert.equal(w.document.querySelector('.key-title h3').textContent,'<test>');
  assert.equal(w.document.querySelector('.key-title test'),null);
  w.document.querySelector('#add-key').click();
  assert.equal(w.document.querySelector('#modal').open,true);
  assert.ok(w.document.querySelector('#new-key-name'));
  w.document.querySelector('#modal-close').click();

  // Playground tab
  w.document.querySelector('[data-tab=playground]').click();await tick();
  assert.equal(w.document.querySelector('#chat-model').textContent,'liuxing');
  assert.equal(w.document.querySelector('#thinking-control').hidden,true);
  overview.config.thinking_enabled=true;await w.testRefresh();
  assert.equal(w.document.querySelector('#thinking-control').hidden,false);
  overview.applied.context_length=1024;await w.testRefresh();
  assert.match(w.document.querySelector('#chat-image-limit').textContent,/0\.26 MP/);
  w.document.querySelector('#chat-input').value='What is 6 times 7?';
  w.document.querySelector('#chat-form').dispatchEvent(new w.Event('submit',{bubbles:true,cancelable:true}));
  await tick();await tick();
  assert.equal(JSON.parse(calls.find(c=>c.url==='/api/playground').options.body).max_tokens,256);
  assert.match(w.document.querySelector('#chat-messages').textContent,/42/);
  overview.applied.context_length=8192;

  // Live language switching (en -> zh-TW -> zh-CN) + localStorage persistence
  const langSel=w.document.querySelector('#lang-select');
  langSel.value='zh-TW';langSel.dispatchEvent(new w.Event('change'));
  assert.equal(w.document.documentElement.lang,'zh-TW');
  assert.equal(w.localStorage.getItem('mavi_lang'),'zh-TW');
  assert.equal(w.document.querySelector('#breadcrumb-title').textContent,'線上除錯');
  langSel.value='zh-CN';langSel.dispatchEvent(new w.Event('change'));
  assert.equal(w.document.documentElement.lang,'zh-CN');
  assert.match(w.document.querySelector('#chat-image-limit').textContent,/万像素/);
  langSel.value='en';langSel.dispatchEvent(new w.Event('change'));

  // Overview + stop + dynamic RTX 5090 badge + custom gateway port
  w.document.querySelector('[data-tab=overview]').click();await tick();
  w.document.querySelector('#toggle-engine').click();
  assert.match(w.document.querySelector('#modal-title').textContent,/Stop inference/);
  const confirm=Array.from(w.document.querySelectorAll('#modal-actions button')).find(b=>b.textContent.includes('Confirm'));
  confirm.click();await tick();await tick();
  assert.ok(calls.find(c=>c.url==='/api/control/stop'&&c.options.headers['X-CSRF-Token']==='csrf-test'));

  w.document.querySelector('[data-tab=logs]').click();await tick();
  assert.equal(w.document.querySelector('#engine-logs').textContent,'example log');
  w.document.querySelector('#menu-toggle').click();
  assert.ok(w.document.querySelector('#sidebar').classList.contains('open'));
  w.document.querySelector('#sidebar-scrim').click();
  assert.ok(!w.document.querySelector('#sidebar').classList.contains('open'));

  assert.equal(w.document.querySelector('#sidebar-host').textContent,'mavi-test-host');
  assert.equal(w.document.querySelector('#gpu-device-tag').textContent,'RTX 4090 · SM 8.9');
  assert.equal(w.document.querySelector('#settings-gpu-badge').textContent,'RTX 4090 · 24 GB · SM 8.9');
  assert.equal(w.document.querySelector('#sidebar-engine').textContent,'vLLM');
  overview.gateway_port=18080;overview.engine_backend='llamacpp';
  overview.runtime.hardware.gpu_name='NVIDIA GeForce RTX 5090';
  overview.runtime.hardware.compute_cap='12.0';
  overview.runtime.hardware.gpu_total=32607;
  await w.testRefresh();
  assert.equal(w.document.querySelector('#gpu-device-tag').textContent,'RTX 5090 · SM 12.0');
  assert.equal(w.document.querySelector('#settings-gpu-badge').textContent,'RTX 5090 · 32 GB · SM 12.0');
  assert.equal(w.document.querySelector('#sidebar-engine').textContent,'llama.cpp');
  assert.ok(w.document.querySelector('#endpoint-text').textContent.includes(':18080/v1'));

  console.log('PASS: i18n auto-detect (en/zh-CN/zh-TW), live language switching, login, dashboard, dynamic GPU/RTX40-50 badges, capacity autofill, key dialog/escaping, thinking controls, protected engine stop, logs, responsive navigation');
  dom.window.close();
})().catch(e=>{console.error(e);dom.window.close();process.exitCode=1});
