// Run from the repository root with node Scripts/test_my_devices85.cjs.
// Build 85: the window's page My devices and the card on Home. Real window code, phones and an engine that are made up.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const source = fs.readFileSync(process.argv[2] || 'Companion/ui/app.js', 'utf8').replace(/\r\n/g,'\n');
const html = fs.readFileSync('Companion/ui/index.html', 'utf8').replace(/\r\n/g,'\n');
function part(first, next) {
 const a=source.indexOf(first), b=source.indexOf(next,a+first.length);
 assert.ok(a>=0 && b>a,first); return source.slice(a,b);
}
const said=[], asked=[], answers={}, copied=[];
// Made-up parts of the window for the texts, each with only what the code asks of it.
const made={}; const part87=id=>made[id] ||= {id,value:'',innerHTML:'',hidden:true,title:'',disabled:false,classes:new Set(),on:{},focused:0,
 classList:{add(c){ made[id].classes.add(c); },remove(c){ made[id].classes.delete(c); },toggle(c,on){ on?made[id].classes.add(c):made[id].classes.delete(c); }},
 setAttribute(k,v){ made[id][k]=v; },addEventListener(k,f){ made[id].on[k]=f; },focus(){ made[id].focused++; },querySelector:q=>part87(id+q),selectionStart:0,selectionEnd:0,
 setRangeText(t,a,b){ made[id].value=made[id].value.slice(0,a)+t+made[id].value.slice(b); }};
const box=part87('#txText'); let later=null;
const context=vm.createContext({console,Date,Math,JSON,crypto:globalThis.crypto,Uint8Array,
 CONN_ICON:{usb:'<usb>',wifi:'<wifi>'}, navigator:{clipboard:{writeText:async t=>{ if(answers.noClipboard) throw new Error('no'); copied.push(t); },readText:async()=>{ if(answers.noClipboard) throw new Error('no'); return answers.windows??''; }}},
 document:{hidden:false,hasFocus:()=>answers.front!==false}, requestAnimationFrame:f=>f(),
 api:async(path,init)=>{ asked.push([path,init&&init.json]); const a=answers[path]; if(a instanceof Error) throw a; return a||{}; },
 toast:(kind,text)=>said.push(kind+': '+text), sfx:()=>{}, fail:(e,what)=>said.push('red: '+what), trustLoad:()=>{}, pollStatus:()=>{}, setTimeout:f=>{ later=f; return 0; }, toastT:7, clearTimeout:t=>said.push('stays '+t),
 dvPage:{querySelector:()=>null}, $:part87, dvDraw:()=>{}, DV:{devs:[]},
 // Build 86: a Companion without a way in from outside. `test_away86.cjs` has the rest.
 ST:{away:{built:false}}, awDraw:()=>{},
});
const run=code=>vm.runInContext(code,context);
run(part('/* The drawings are ours','function dvDraw() {'));
run(part('function awState() {','/* The same words as the engine'));
run(part('/* Text: it is new until','/* Home: the card of the phone'));
run(part('function trustRender(j) {','// Build 76 review (B76-17): the same short ID'));
run(part('function homeFacts(d, asked) {','const devName = '));
run(part('function dvModel(d) {','homeMain.addEventListener'));
run('function esc(s) { return String(s).replace(/[&<>"]/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", \'"\': "&quot;" }[c])); }');
const call=(name,...args)=>{ context.args=args; return run(`${name}(...args)`); };
const text=h=>h.replace(/<svg[\s\S]*?<\/svg>/g,'').replace(/<[^>]+>/g,'|').replace(/\|+/g,'|');
const now=Math.round(Date.now()/1000), last={at:now-20,os:'27.2.1',model:'iPhone18,3',free:112_000_000_000,total:255_900_000_000,battery:76,charging:true,shares:['photos','app_files','on_my_iphone'],folders:0};
const phone=(more={})=>({pairing_id:'p1',name:'My phone',system:'ios',kind:'phone',title:'iPhone 17',shape:'island',state:'approved',connected:true,active:true,way:'usb',cable:true,wifi:true,
 allow:[],last,box_gb:256,memory_gb:8,app:'2.0.85',seen:1_800_000_000,last_way:'usb',text:null,...more});
const page=(d,asked='ok')=>call('dvParts',d,asked).map(p=>p[1]).join('\n');

// 1. Connected, over the cable: what the picture shows, and the way that isn't in use can be chosen.
{
 const p=page(phone()), t=text(p);
 for(const word of ['My phone','iPhone 17','Connected · Cable','Open files','Send text','Disconnect','In use','Switch','Away|Build 86','76 %, charging','8 GB','iOS|27.2.1','NewExplorer|2.0.85','256 GB','112 GB free','Photos, App files and On My iPhone','You change it on the iPhone.','Revoke trust'])
  assert.ok(t.includes(word),`${word} in ${t}`);
 assert.ok(p.includes('data-act="way-wifi"') && !p.includes('data-act="way-usb"'));
 assert.ok(/data-act="write" disabled/.test(p),'no text without the word');
 const over=page(phone({way:'wifi',allow:['clipboard']}));
 assert.ok(over.includes('data-act="way-usb"') && !over.includes('data-act="way-wifi"') && !/data-act="write" disabled/.test(over) && over.includes('data-word="clipboard" checked'));
 assert.ok(text(page(phone({cable:false,way:'wifi'}))).includes('Cable|Not plugged in'));
}
// 2. Offline: the same page in grey, with the last values and their time, and no button that needs the phone.
{
 const p=page(phone({connected:false,active:false,way:'',cable:false,wifi:false,last_way:'wifi'})), t=text(p);
 for(const word of ['Last seen ','over Wi-Fi','Open NewExplorer on this iPhone, then it connects by itself.','Storage · ','Details · ','112 GB free','Remove this iPhone']) assert.ok(t.includes(word),word);
 for(const act of ['open','write','disconnect','way-usb','revoke']) assert.ok(!p.includes(`data-act="${act}"`),act);
 assert.ok(p.includes('dvpic big off') && !t.includes('Away'));
 // Disconnected here: it needs a tap, nothing else.
 const paused=page(phone({paused:true})); assert.ok(paused.includes('data-act="connect"') && paused.includes('data-act="revoke"') && !paused.includes('data-act="open"'));
}
// 3. A new phone asks here, with its code. One that isn't trusted any more can only be forgotten.
{
 const p=page(phone({state:'pending',connected:false,code:'482 913',last:{}})); assert.ok(p.includes('482 913') && p.includes('data-act="approve"') && p.includes('data-act="decline"') && !p.includes('data-act="revoke"'));
 for(const state of ['legacy','revoked']) { const q=page(phone({state,connected:false,last:{}})); assert.ok(q.includes('data-act="forget"') && !q.includes('data-act="connect"')); }
}
// 4. Nothing assumes an iPhone, and nothing that a phone says can become a part of the page.
{
 const d=phone({system:'android',title:'Example One',shape:'plain',name:'<img src=x onerror=1>',app:'"><u>',last:{...last,os:'<i>18</i>',model:''},text:{id:'0123456789abcdef',begins:'<script>',chars:9}});
 const p=page(d)+call('dvListHtml',[d],'p1','ABCD')+call('homeFacts',d); assert.ok(!/iPhone/.test(text(p).replace(/On My iPhone/g,'')),text(p));
 for(const bad of ['<img','<i>18','<script>','"><u>']) assert.ok(!p.includes(bad),bad);
 assert.ok(text(p).includes('Text from your phone') && text(p).includes('Android'));
}
// 5. Without details: an older app is told so, and no empty line stands there.
{
 const none=phone({last:{},box_gb:null,memory_gb:null,title:'iPhone',shape:'plain'});
 assert.ok(text(page(none,'older')).includes('Update NewExplorer on this iPhone')); assert.ok(text(page(none,undefined)).includes('Asking the iPhone'));
 assert.ok(!text(page(none,'older')).includes('Storage|') && !text(page(none,'older')).includes('undefined') && !text(page(none,'older')).includes('null'));
}
// 5b. Values of an earlier time: the phone is here, but it hasn't said new ones yet, doesn't answer, or its app is too old for it. They have
// their time on the page, in the list and on Home, and what went wrong is said too.
{
 const old=phone({last:{...last,at:now-86_400}}), of=call('dvWhen',now-86_400);
 for(const [asked,words] of [['ok','Asking the iPhone…'],[undefined,'Asking the iPhone…'],['not_here',"didn't answer"],['older','Update NewExplorer on this iPhone']]) {
  const t=text(page(old,asked)); for(const word of [words,'Storage · '+of,'Details · '+of,'112 GB free','76 %']) assert.ok(t.includes(word),`${asked}: ${word} in ${t}`);
  const home=text(call('homeFacts',old,asked)); assert.ok(home.includes('Storage · '+of)&&home.includes('Battery · '+of),home);
 }
 assert.ok(text(call('dvListHtml',[old],'p1','')).includes('112 GB free, 76 % · '+of));
 // A minute-old answer, and the last question had none: the list says the time too, as the page and Home do.
 for(const [asked,has] of [['ok',false],['not_here',true],['older',true]]) { context.DV.asked={p1:{said:asked}}; assert.equal(text(call('dvListHtml',[phone()],'p1','')).includes('76 % · today, '),has,asked); }
 delete context.DV.asked;
 const failed=text(page(phone(),'not_here')); assert.ok(failed.includes("didn't answer")&&failed.includes('Storage · today, '),'the last question had no answer');
 for(const h of [page(phone()),page(phone(),undefined),call('homeFacts',phone(),'ok'),call('dvListHtml',[phone()],'p1','')]) assert.ok(!/ · (today|yesterday)|Asking/.test(text(h)),text(h));
}
// 6. The list: who asks comes first, then who is here. Two with one name show their ID.
{
 const l=call('dvListHtml',[phone({pairing_id:'a',connected:false,short_id:'AAAA'}),phone({pairing_id:'b',short_id:'BBBB'}),phone({pairing_id:'c',state:'pending',name:'New one'}),phone({pairing_id:'d',state:'revoked',name:'Gone'})],'b','ABCD'), t=text(l);
 const at=w=>{ const i=t.indexOf(w); assert.ok(i>=0,w); return i; };
 assert.ok(at('Asks for trust')<at('Connected') && at('Connected')<at('Offline') && at('Offline')<at('No longer trusted') && at("This PC's ID: ABCD")>0);
 assert.ok(t.includes('ID AAAA') && t.includes('ID BBBB') && !t.includes('· ID undefined')); assert.ok(t.includes('Cable, Wi-Fi ready') && t.includes('112 GB free, 76 %'));
 assert.equal((l.match(/aria-current/g)||[]).length,1); assert.ok(text(call('dvListHtml',[],'','')).includes('No phone is trusted yet'));
}
// 7. Sizes, times, shapes.
{
 for(const [n,s] of [[1_000_000_000_000,'1 TB'],[1_234_000_000_000,'1.2 TB'],[4_250_000_000,'4.3 GB'],[111_600_000_000,'112 GB'],[0,'0.0 GB']]) assert.equal(call('dvGB',n),s);
 const now=new Date(2026,11,30,20,0), s=(...d)=>new Date(...d).getTime()/1000;
 assert.ok(call('dvWhen',s(2026,11,30,18,40),now).startsWith('today, ')); assert.ok(call('dvWhen',s(2026,11,29,18,40),now).startsWith('yesterday, '));
 assert.ok(!/2026/.test(call('dvWhen',s(2026,10,12),now)) && /2025/.test(call('dvWhen',s(2025,10,12),now)));
 const shapes=['island','notch','home','plain','something'].map(k=>call('phoneSvg',k,32,false).replace(/ph\d+/g,'')); assert.equal(new Set(shapes.slice(0,4)).size,4); assert.equal(shapes[4],shapes[3]);
}
// 8. Copy: the text is taken only once Windows has it. Send: a second try has the same number, another text another one.
(async()=>{
 answers['/_nx_ui/clipboard/copy']={text:'hello'}; answers.noClipboard=true;
 await call('dvCopy',phone(),'0123456789abcdef'); assert.deepEqual(asked.map(a=>a[0]),['/_nx_ui/clipboard/copy']); assert.deepEqual(said,['red: Couldn\'t copy the text']);
 answers.noClipboard=false; await call('dvCopy',phone(),'0123456789abcdef'); assert.deepEqual(copied,['hello']); assert.equal(asked.at(-1)[0],'/_nx_ui/clipboard/taken');
 const send='/_nx_ui/clipboard/send', to=phone({allow:['clipboard']}); context.DV.devs=[to]; const sent=()=>asked.filter(a=>a[0]===send).map(a=>a[1]);
 box.value='  '; await call('txSend'); assert.equal(sent().length,0,'nothing to send');
 box.value='a link'; answers[send]=new Error('gone'); await call('txSend'); const first=sent().at(-1); assert.match(first.id,/^[0-9a-f]{32}$/); assert.deepEqual([first.text,first.pairing_id,box.value],['a link','p1','a link']);
 delete answers[send]; await call('txSend'); assert.deepEqual([sent().at(-1).id,box.value],[first.id,'']);
 box.value='a link'; await call('txSend'); assert.notEqual(sent().at(-1).id,first.id);
 // 8b. The answer to the first text comes while a second one is being written: the second one stays.
 const engine=context.api; let go; const slow=new Promise(r=>go=r); context.api=async(path,init)=>{ asked.push([path,init&&init.json]); if(path===send) await slow; return {}; };
 box.value='first'; const going=call('txSend'); box.value='a newer one'; go(); await going; assert.deepEqual([box.value,sent().at(-1).text],['a newer one','first']);
 await call('txSend'); assert.deepEqual([box.value,sent().at(-1).text],['','a newer one']); context.api=engine;
 // 8c. Windows has the text, and the engine couldn't be told: it isn't copied or shown again, and the engine is told with the next list.
 const paths=()=>asked.map(a=>a[0].split('/').pop()); let lost=true; copied.length=asked.length=0;
 context.api=async(path,init)=>{ asked.push([path,init&&init.json]); if(path.endsWith('/taken')&&lost) throw new Error('gone'); return {text:'once'}; };
 await call('dvCopy',phone(),'aaaabbbbccccdddd'); assert.deepEqual([copied,paths(),said.at(-1)],[['once'],['copy','taken'],'ok: Copied']);
 lost=false; const listed=[phone({text:{id:'aaaabbbbccccdddd',begins:'once',chars:4}}),phone({pairing_id:'p2',text:{id:'eeeeffff00001111',begins:'new',chars:3}})];
 context.trustNote={}; context.navs=[{dataset:{nav:'devices'},classList:{toggle:(name,on)=>context.dot=on}}]; context.cur='home'; context.homeDevices=()=>{}; context.DV.told=new Set();
 call('trustRender',{devices:listed}); assert.deepEqual([listed[0].text,listed[1].text.id,paths().at(-1),copied.length],[null,'eeeeffff00001111','taken',1]);
 assert.equal(context.dot,false,'a text has its own sign'); assert.ok(!said.some(w=>/Text from/.test(w)));
 // 8e. Build 87: the bar stands on every page, with who, the beginning, Copy and Show. The newest first, and the sign stays until somebody has looked.
 {
  context.api=engine; const bar=made['#txBar'], btn=made['#txBtn'], scrim=made['#txScrim'], rows=made['#txList'], who=made['#txTo'], click=(el,data)=>el.on.click({target:{closest:()=>({dataset:data})}});
  const news=(pid,id,ago,more={})=>phone({pairing_id:pid,name:'Phone '+pid,allow:['clipboard'],text:{id,begins:'<b>line</b> one',chars:900,ago},...more});
  context.DV.devs=[news('a','1111222233334444',50),news('b','5555666677778888',5)]; call('txDraw');
  assert.ok(!bar.hidden && btn.classes.has('new')); const t=text(bar.innerHTML); assert.ok(t.includes('Text from Phone b')&&t.includes('&lt;b&gt;line&lt;/b&gt; one…')&&t.includes('Copy')&&t.includes('Show')&&!bar.innerHTML.includes('<b>line'),t);
  assert.ok(!/b>line/.test(btn.title+btn['aria-label']),'the sign has no words of it');
  await click(bar,{tx:'later',id:'5555666677778888'}); assert.ok(bar.innerHTML.includes('Phone a')&&btn.classes.has('new'),'the other one comes, and the sign stays');
  copied.length=asked.length=0; answers['/_nx_ui/clipboard/copy']={text:'line one and the rest'}; await click(bar,{tx:'copy',pid:'a',id:'1111222233334444'}); call('txDraw');
  assert.deepEqual([copied,asked.map(a=>a[1].pairing_id)],[['line one and the rest'],['a','a']]); assert.ok(bar.hidden);
  // The list of both directions, and one device that is chosen already. With several somebody chooses, and nobody takes the place of one that has gone.
  answers['/_nx_ui/clipboard/seen']=answers['/_nx_ui/clipboard/list']={texts:[{id:'x1',pairing_id:'b',name:'Phone b',mine:false,new:true,begins:'from <i>it</i>',chars:13,ago:3},{id:'x2',pairing_id:'a',name:'Phone a',mine:true,new:false,begins:'to it',chars:5,ago:125}]};
  context.DV.devs=[news('b','5555666677778888',5)]; asked.length=0; await click(bar,{tx:'show'}); await 0; await 0;
  assert.ok(!scrim.hidden && bar.hidden); assert.deepEqual(asked.map(a=>a[0]),['/_nx_ui/clipboard/seen']); assert.equal(text(who.innerHTML),'To Phone b');
  const list=text(rows.innerHTML); for(const w of ['From Phone b · just now','from &lt;i&gt;it&lt;/i&gt;|','To Phone a · 2 min ago','to it|']) assert.ok(list.includes(w),`${w} in ${list}`); assert.equal((rows.innerHTML.match(/data-tx="copy"/g)||[]).length,2);
  answers.front=false; asked.length=0; await call('txLoad'); assert.deepEqual(asked.map(a=>a[0]),['/_nx_ui/clipboard/list'],'behind another window nobody has looked'); delete answers.front;
  const button=made['#txScrim[data-tx="send"]'], pick=(devs,to)=>{ context.DV.devs=devs; run(`TX.to=${JSON.stringify(to)}`); call('txDraw'); return [call('txChosen',devs,to)?.pairing_id||null,button.disabled]; };
  const a=news('a','1',1), b=news('b','2',1), away=news('b','2',1,{connected:false}), shut=news('b','2',1,{allow:[]});
  assert.deepEqual([pick([a,shut],''),pick([a,b],''),pick([a,b],'b'),pick([a,away],'b'),pick([away],''),pick([shut],'')],[['a',false],[null,true],['b',false],[null,true],[null,true],[null,true]]);
  assert.ok(who.innerHTML.includes('turn on')); pick([away],''); assert.ok(text(who.innerHTML).includes('No device is here now')); pick([a,b],''); assert.equal((who.innerHTML.match(/data-tx="to"/g)||[]).length,2);
  await click(scrim,{tx:'to',pid:'b'}); assert.ok(who.innerHTML.includes('data-pid="b" aria-pressed="true"')&&!button.disabled);
  // Paste puts it where the cursor is. When Windows doesn't let it, the field waits for Ctrl+V.
  box.value='see '; box.selectionStart=box.selectionEnd=4; answers.windows='https://example.com'; await call('txPaste'); assert.equal(box.value,'see https://example.com');
  answers.noClipboard=true; await call('txPaste'); assert.ok(said.at(-1).includes('Ctrl+V')&&box.value==='see https://example.com'); answers.noClipboard=false;
  answers['/_nx_ui/clipboard/clear']={texts:[]}; await click(scrim,{tx:'clear'}); assert.ok(text(rows.innerHTML).includes('No texts now')&&made['#txScrim[data-tx="clear"]'].disabled);
  call('txClose'); assert.ok(!scrim.classes.has('on')); later(); assert.ok(scrim.hidden); box.value=''; asked.length=said.length=0;
 }
 // 8d. Switch: something is seen at once, also while nobody answers yet. A second tap does nothing. After a no, the button is there again.
 {
  let go, stop; asked.length=said.length=0; context.api=(path,init)=>{ asked.push([path,init.json]); return new Promise((ok,no)=>{ go=ok; stop=no; }); };
  const cable=()=>page(phone()).includes('data-act="way-wifi"'); assert.ok(cable());
  const first=call('dvSwitch','wifi'); assert.deepEqual(said,['warn: Connecting over Wi-Fi…','stays 7']); assert.ok(!cable()&&text(page(phone())).includes('Wi-Fi|Switching…'));
  await call('dvSwitch','wifi'); assert.equal(asked.length,1,'one question'); go({}); await first; assert.ok(!cable(),'until the new way is known'); later(); assert.ok(cable());
  const second=call('dvSwitch','wifi'); stop(new Error('no')); await second; assert.ok(cable()); assert.match(said.at(-1),/^red/); assert.equal(asked.length,2);
 }
 // 9. The page has every element that the code asks for, and the old list is gone.
 for(const id of ['pill','txBtn','txBar','txScrim','txList','txTo','txText','dvList','dvPage','trustNote','devName','devNote','devChip','devFacts','homeOthers']) assert.equal(html.split(`id="${id}"`).length,2,id);
 assert.ok(!/trustCard|trustList|btnTrust/.test(html+source)); const order=JSON.parse(/const ORDER = (\[.*?\]);/.exec(source)[1]);
 const navs=[...html.matchAll(/<a class="nav[^"]*"[^>]*title="([^"]+)"/g)].map(m=>m[1]), pages=[...html.matchAll(/data-pg="([a-z]+)"/g)].map(m=>m[1]);
 assert.deepEqual(navs,['Home','My devices','This PC','Photos','iPhone Files','Settings']); assert.deepEqual([...order].sort(),[...pages].sort()); assert.equal(order.indexOf('devices'),1);
 console.log('My devices in the window: 9 of 9.');
})().catch(e=>{ console.error(e); process.exit(1); });
