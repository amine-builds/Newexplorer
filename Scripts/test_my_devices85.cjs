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
const box={value:'',focus(){}};
const context=vm.createContext({console,Date,Math,JSON,crypto:globalThis.crypto,Uint8Array,
 CONN_ICON:{usb:'<usb>',wifi:'<wifi>'}, navigator:{clipboard:{writeText:async t=>{ if(answers.noClipboard) throw new Error('no'); copied.push(t); }}},
 api:async(path,init)=>{ asked.push([path,init&&init.json]); const a=answers[path]; if(a instanceof Error) throw a; return a||{}; },
 toast:(kind,text)=>said.push(kind+': '+text), sfx:()=>{}, fail:(e,what)=>said.push('red: '+what), trustLoad:()=>{}, pollStatus:()=>{}, setTimeout:()=>0,
 dvPage:{querySelector:()=>null}, $:()=>box, dvDraw:()=>{}, DV:{write:'x'},
});
const run=code=>vm.runInContext(code,context);
run(part('/* The drawings are ours','function dvDraw() {'));
run(part('/* Text: Copy takes it only once','/* Home: the card of the phone'));
run(part('function homeFacts(d) {','const devName = '));
run(part('function dvModel(d) {','homeMain.addEventListener'));
run('function esc(s) { return String(s).replace(/[&<>"]/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", \'"\': "&quot;" }[c])); }');
const call=(name,...args)=>{ context.args=args; return run(`${name}(...args)`); };
const text=h=>h.replace(/<svg[\s\S]*?<\/svg>/g,'').replace(/<[^>]+>/g,'|').replace(/\|+/g,'|');
const last={at:1_800_000_000,os:'27.2.1',model:'iPhone18,3',free:112_000_000_000,total:255_900_000_000,battery:76,charging:true,shares:['photos','app_files','on_my_iphone'],folders:0};
const phone=(more={})=>({pairing_id:'p1',name:'My phone',system:'ios',kind:'phone',title:'iPhone 17',shape:'island',state:'approved',connected:true,active:true,way:'usb',cable:true,wifi:true,
 allow:[],last,box_gb:256,memory_gb:8,app:'2.0.85',seen:1_800_000_000,last_way:'usb',text:null,...more});
const page=(d,asked='ok',write=false)=>call('dvParts',d,asked,write).map(p=>p[1]).join('\n');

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
 const send='/_nx_ui/clipboard/send'; box.value='  '; const before=asked.length; await call('dvSend',phone()); assert.equal(asked.length,before,'nothing to send');
 box.value='a link'; answers[send]=new Error('gone'); await call('dvSend',phone()); const first=asked.at(-1)[1]; assert.match(first.id,/^[0-9a-f]{32}$/); assert.equal(first.text,'a link');
 box.value='a link'; delete answers[send]; await call('dvSend',phone()); assert.equal(asked.at(-1)[1].id,first.id);
 box.value='a link'; await call('dvSend',phone()); assert.notEqual(asked.at(-1)[1].id,first.id);
 // 9. The page has every element that the code asks for, and the old list is gone.
 for(const id of ['dvList','dvPage','trustNote','devName','devNote','devChip','devFacts','homeOthers']) assert.equal(html.split(`id="${id}"`).length,2,id);
 assert.ok(!/trustCard|trustList|btnTrust/.test(html+source)); const order=JSON.parse(/const ORDER = (\[.*?\]);/.exec(source)[1]);
 const navs=[...html.matchAll(/<a class="nav[^"]*"[^>]*title="([^"]+)"/g)].map(m=>m[1]), pages=[...html.matchAll(/data-pg="([a-z]+)"/g)].map(m=>m[1]);
 assert.deepEqual(navs,['Home','My devices','This PC','Photos','iPhone Files','Settings']); assert.deepEqual([...order].sort(),[...pages].sort()); assert.equal(order.indexOf('devices'),1);
 console.log('My devices in the window: 9 of 9.');
})().catch(e=>{ console.error(e); process.exit(1); });
