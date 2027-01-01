// Run from the repository root with node Scripts/test_away86.cjs.
// Build 86: Away in the window: the card on My devices and on Home, the help for the router and the window for the address.
// Real window code, an engine that is made up.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const source = fs.readFileSync(process.argv[2] || 'Companion/ui/app.js', 'utf8').replace(/\r\n/g,'\n');
const html = fs.readFileSync('Companion/ui/index.html', 'utf8').replace(/\r\n/g,'\n');
function part(first, next) {
 const a=source.indexOf(first), b=source.indexOf(next,a+first.length);
 assert.ok(a>=0 && b>a,first); return source.slice(a,b);
}
/* Just enough of a page: a box keeps its HTML, finds its fields by their id and knows its buttons. */
function box(name) {
 const b={name,hidden:true,on:{},cls:new Set(),fields:{},focused:'',classList:{add:c=>b.cls.add(c),remove:c=>b.cls.delete(c)},
  addEventListener:(k,f)=>b.on[k]=f, contains:()=>false, focus(){}, replaceChildren(){ b.innerHTML=''; }};
 let kept=''; Object.defineProperty(b,'innerHTML',{get:()=>kept,set:v=>{ kept=v; b.drawn=(b.drawn||0)+1; b.fields={};
  for(const m of v.matchAll(/<(input|p)\b[^>]*\bid="(\w+)"[^>]*>/g)) b.fields[m[2]]={id:m[2],tagName:m[1].toUpperCase(),value:(/value="([^"]*)"/.exec(m[0])||[,''])[1],textContent:'',focus(){ b.focused=m[2]; }}; }});
 b.querySelector=q=>{ const id=/^#(\w+)$/.exec(q); if(id) return b.fields[id[1]]||null; if(q==='input') return Object.values(b.fields).find(f=>f.tagName==='INPUT')||null;
  const act=/^\[data-aw="(\w+)"\]/.exec(q); return act&&b.innerHTML.includes(`data-aw="${act[1]}"`)?{focus(){ b.focused=act[1]; },click(){ b.clicked=act[1]; }}:null; };
 return b;
}
const awTop=box('top'), awHome=box('home'), awScrim=box('scrim'), awAsk=box('ask'), pages={devices:{}}, asked=[], said=[], went=[], copied=[]; let engine;
const context=vm.createContext({console,Date,Math,JSON,CSS:{escape:s=>s},document:{activeElement:null},ws:{},homeMain:{},pages,
 $:(q,root)=>q==='#awTop'?awTop:q==='#awHome'?awHome:q==='#awScrim'?awScrim:q==='#awAsk'?awAsk:root.querySelector(q),
 api:async(path,init)=>{ asked.push(JSON.parse(JSON.stringify(init.json))); return engine(init.json); }, why:e=>'noted: '+e.message, fail:e=>said.push(e.message), toast:(k,t)=>said.push(t), sfx:()=>{},
 go:p=>went.push(p), pollStatus:()=>went.push('status'), dvDraw:()=>{}, trustLoad:()=>went.push('trust'), requestAnimationFrame:f=>f(), setTimeout:f=>{ context.later=f; return 1; }, clearTimeout:()=>{},
 navigator:{clipboard:{writeText:async t=>copied.push(t)}}, CONN_ICON:{usb:'',wifi:''}, DV:{devs:[]}, ST:{away:{built:false}},
});
const run=code=>vm.runInContext(code,context);
run('function esc(s) { return String(s).replace(/[&<>"]/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", \'"\': "&quot;" }[c])); }');
run(part('/* The drawings are ours','function dvDraw() {')); run(part('const awTop = ','onShow.settings = () => {'));
const call=(name,...args)=>{ context.args=args; return run(`${name}(...args)`); };
const text=h=>h.replace(/<svg[\s\S]*?<\/svg>/g,'').replace(/<[^>]+>/g,'|').replace(/(\|\s*)+/g,'|');
const phone=(more={})=>({pairing_id:'p1',name:'My phone',system:'ios',state:'approved',connected:true,active:true,way:'wifi',wifi:true,allow:['away'],away_key:true,last:{},shape:'island',...more});
const closed={built:true,open:false,left:0,port:28431,address:'203.0.113.7',name:'',dynu:'',home:'192.0.2.20',home_changed:false,rule:true,router:'192.168.1.1',last_use:null,kept_out:0,notice:null};
const open={...closed,open:true,left:12*3600,kept_out:12,last_use:{pairing:'p1',at:Math.round(Date.now()/1000)}};
const state=s=>{ context.ST={away:{...s}}; call('awDraw'); };
const press=async(b,act,more={})=>{ assert.ok(b.innerHTML.includes(`data-aw="${act}"`),`${b.name} has no ${act}`); const el={dataset:{aw:act,...more},disabled:false,textContent:'',isConnected:true,focus(){ b.back=true; }}; await b.on.click({target:{closest:()=>el},preventDefault(){}}); return el; };
const words=(b,...all)=>{ const t=text(b.innerHTML); for(const w of all) assert.ok(t.includes(w),`${w} in ${t}`); return t; };

(async()=>{
 // 1. A Companion without a way in: no card, no switch, and the page of a phone says "Build 86".
 {
  state({built:false}); assert.deepEqual([awTop.innerHTML,awHome.innerHTML],['','']);
  const p=call('dvParts',phone(),'ok',false).map(x=>x[1]).join(''); assert.ok(text(p).includes('Away|Build 86') && !p.includes('data-word="away"'));
  call('awShow','help'); assert.ok(awScrim.hidden,'and no window of it opens');
 }
 // 2. Closed: 12 hours are chosen, 7 days can be. Open asks the engine for exactly that.
 {
  context.DV.devs=[phone()]; state(closed);
  words(awTop,'Away is closed','Nobody gets in from outside.','Router help','12 hours|7 days|Always','Open'); words(awHome,'Away is closed','Nobody gets in from outside.');
  assert.ok(/data-h="12" aria-pressed="true"/.test(awTop.innerHTML)); await press(awTop,'hours',{h:'168'}); assert.ok(/data-h="168" aria-pressed="true"/.test(awTop.innerHTML));
  engine=()=>({...open,left:7*24*3600}); await press(awTop,'open'); assert.deepEqual(asked,[{action:'open',hours:168}]); words(awTop,'Away is open until ','Close now');
  await press(awHome,'close'); assert.deepEqual(asked.at(-1),{action:'close'});
  // It didn't open: the reason is said, and the button works again.
  state(closed); engine=()=>{ throw Object.assign(new Error('Another program on this PC uses this port.'),{status:409}); }; const b=await press(awTop,'open'); assert.deepEqual([said.at(-1),b.disabled,went.at(-1)],['Another program on this PC uses this port.',false,'status']);
  await press(awHome,'devices'); assert.equal(went.at(-1),'devices');
 }
 // 3. Open: until when, who, last use, address and port, and how many were kept out.
 {
  context.DV.devs=[phone(),phone({pairing_id:'p2',name:'Tablet'}),phone({pairing_id:'p3',name:'Old one',allow:[]}),phone({pairing_id:'p4',name:'Away here',paused:true}),phone({pairing_id:'p5',name:'Gone',state:'revoked'})]; state(open);
  const t=words(awTop,'Then it closes by itself.','May come in|My phone and Tablet','Last use|Today, ','Address and port|203.0.113.7|Port 28431','Change','Kept out today|12'); for(const no of ['Old one','Away here','Gone','undefined','null']) assert.ok(!t.includes(no),no);
  words(awHome,'My phone and Tablet may come in from outside.');
  context.DV.devs=[phone({allow:[]})]; state({...open,last_use:null,address:''}); words(awTop,'Nobody yet','You allow a phone on its page.','Last use|Not yet','Not typed yet','Type it'); words(awHome,'No phone is set up to come in yet.');
  // Allowed here, and its Set up is still to come: it has no key, so it doesn't come in.
  context.DV.devs=[phone({away_key:false}),phone({pairing_id:'p2',name:'Tablet'})]; state({...open,last_use:null,left:open.left-60}); assert.ok(!words(awTop,'May come in|Tablet').includes('My phone')); words(awHome,'Tablet may come in from outside.');
  context.DV.devs=[phone({away_key:false})]; state({...open,left:open.left-120}); words(awTop,'Nobody yet'); words(awHome,'No phone is set up to come in yet.'); context.DV.devs=[phone()];
  // An answer that comes a second later doesn't draw the card again. Another end does.
  state(open); const n=awTop.drawn, was=awTop.innerHTML; state({...open,left:open.left-1}); assert.equal(awTop.drawn,n); state({...open,left:open.left-3600}); assert.notEqual(awTop.innerHTML,was);
 }
 // 3b. Always: the third choice. Open without an end, on both pages, and the engine hears the word.
 {
  context.DV.devs=[phone()]; state(closed); await press(awTop,'hours',{h:'always'}); assert.ok(/data-h="always" aria-pressed="true"/.test(awTop.innerHTML) && /data-h="12" aria-pressed="false"/.test(awTop.innerHTML));
  engine=()=>({...open,always:true,left:7*24*3600}); await press(awTop,'open'); assert.deepEqual(asked.at(-1),{action:'open',hours:'always'});
  const t=words(awTop,'Away is open|','It stays open until you close it, also after a restart.','Close now'); assert.ok(!t.includes('Away is open until') && !t.includes('closes by itself')); assert.ok(!words(awHome,'Away is open|').includes('Away is open until'));
  state(closed); await press(awTop,'hours',{h:'12'}); assert.ok(/data-h="12" aria-pressed="true"/.test(awTop.innerHTML)); context.DV.devs=[phone()];
 }
 // 4. The end in words: today, tomorrow, or with its date.
 {
  const now=new Date(2026,11,31,18,40), at=(...d)=>call('awClock',new Date(...d).getTime(),now);
  assert.ok(at(2026,11,31,23,59).startsWith('today, ')); assert.ok(at(2027,0,1,6,40).startsWith('tomorrow, ')); assert.ok(/7/.test(at(2027,0,7,18,40)) && !/tomorrow|today|2027/.test(at(2027,0,7,18,40)));
 }
 // 5. The page of a phone: its switch and its line.
 {
  const page=d=>call('dvParts',d,'ok',false).map(x=>x[1]).join('');
  state(open); let p=page(phone()); assert.ok(text(p).includes('Away|Ready') && p.includes('data-word="away" checked') && text(p).includes('On: this iPhone gets in while Away is open. Off: only at home.'));
  p=page(phone({away_key:false})); assert.ok(text(p).includes('Away|Not set up') && text(p).includes('Tap Set up on this iPhone at home, then it gets in while Away is open.'));
  p=page(phone({allow:[]})); assert.ok(text(p).includes('Away|Not allowed') && p.includes('data-word="away" aria-label')); state(closed); assert.ok(text(page(phone())).includes('Away|Closed'));
 }
 // 6. What needs a look stands on the card.
 {
  state({...closed,notice:'The clock of this PC was set back, so Away stays closed.'}); words(awTop,'The clock of this PC was set back');
  // Build 87: after a restart its port is still taken. It is tried again until it opens or somebody presses Close now.
  state({...closed,waits:true,notice:'Another program on this PC still uses its port.'});
  for (const box of [awTop,awHome]) { words(box,'Away waits for its port','Another program on this PC still uses its port.','Close now'); assert.equal(box.innerHTML.split('still uses its port').length,2,'said once'); }
  assert.ok(!awTop.innerHTML.includes('data-h=')); asked.length=0; engine=()=>({...closed}); await press(awHome,'close'); assert.deepEqual(asked,[{action:'close'}]); words(awHome,'Away is closed');
  state({...open,notice:'old'}); assert.ok(!awTop.innerHTML.includes('awnote'),'nothing old while it is open');
  for(const s of [open,closed]) { state({...s,home_changed:true,home:'192.0.2.31'}); words(awTop,'another address at home now: |192.0.2.31','Router help'); }
  const named={...open,name:'my-pc.example.net'};
  for(const [d,w] of [['good','Up to date at Dynu'],['asking','Asking Dynu…'],['bad_login',"Dynu didn't take the name or the password"],['no_such_name',"Dynu doesn't know this name"],['blocked','no more updates'],['later','asks again in 10 minutes'],['no_answer','asks again in 10 minutes']]) { state({...named,dynu:d}); words(awTop,'Name and port|my-pc.example.net',w,'Away is open until '); }
 }
 // 7. The window for the address. The name first, as drawn. The password is never shown, not even that a saved one is long.
 {
  state(closed); context.ST.away.address=''; call('awDraw'); state({...open,address:''}); await press(awTop,'name'); assert.ok(!awScrim.hidden && awScrim.cls.has('on') && awScrim.focused==='awName');
  words(awScrim,'Address from outside',"How a phone finds this PC when it's away from home.",'A name|The address','Your internet address can change. A name from Dynu always leads to this PC','Open dynu.com','At Dynu: “IP Update Password”. Not the one of your account.','Windows keeps the password safe on this PC. Dynu is asked only while Away is open.','Cancel','Save');
  assert.ok(/id="awPass"[^>]*type="password"/.test(awScrim.innerHTML)); await press(awScrim,'dynu_page'); assert.deepEqual(asked.at(-1),{action:'dynu_page'});
  Object.assign(awScrim.fields.awName,{value:' my-pc.example.net '}); awScrim.fields.awPass.value=' a b '; engine=()=>{ throw Object.assign(new Error('Type the whole name.'),{status:409}); };
  await press(awScrim,'save'); assert.deepEqual(asked.at(-1),{action:'name',name:'my-pc.example.net',password:' a b '}); assert.equal(awScrim.fields.awErr.textContent,'Type the whole name.'); assert.ok(awScrim.cls.has('on'),'it stays open, with what was typed'); assert.equal(awScrim.fields.awPass.value,' a b ');
  engine=()=>({...open,name:'my-pc.example.net',dynu:'asking'}); await press(awScrim,'save'); assert.ok(!awScrim.cls.has('on')); words(awTop,'my-pc.example.net','Asking Dynu…'); assert.ok(awTop.back,'the focus goes back');
  await press(awTop,'name'); assert.ok(/id="awPass"[^>]*placeholder="Saved"/.test(awScrim.innerHTML) && !/id="awPass"[^>]*value=/.test(awScrim.innerHTML)); await press(awScrim,'cancel');
  // The address alone.
  state(open); await press(awTop,'name'); words(awScrim,'Internet address','“WAN IP”'); assert.ok(!awScrim.innerHTML.includes('awPass')); await press(awScrim,'by',{by:'name'}); assert.ok(awScrim.innerHTML.includes('awPass')); await press(awScrim,'by',{by:'address'});
  engine=()=>({...open,address:'203.0.113.8'}); awScrim.fields.awAddr.value='203.0.113.8'; await press(awScrim,'save'); assert.deepEqual(asked.at(-1),{action:'address',address:'203.0.113.8'});
 }
 // 8. An address that many homes share is said while it is typed. The engine has the same list.
 {
  const rust=/for shared in \[([^\]]+)\]/.exec(fs.readFileSync('Companion/src/away/tests.rs','utf8'))[1].match(/[\d. ]*\d\.\d[\d. ]*/g), kept=/for \(typed, kept\) in \[(.+)\] \{/.exec(fs.readFileSync('Companion/src/away/tests.rs','utf8'))[1].match(/"[^"]+"/g).map(s=>s.slice(1,-1));
  assert.ok(rust.length>=8 && kept.length>=12); for(const a of rust) assert.ok(call('awShared',a),a); for(const a of kept) assert.ok(!call('awShared',a),a);
  for(const [typed,yes] of [['10',false],['10.',false],['10.0.',true],['100.1',false],['100.12',false],['100.127.',true],['100.128.',false],['192.168.1',true]]) assert.equal(call('awShared',typed),yes,typed);
  state(closed); await press(awTop,'help'); const field=awScrim.fields.awAddr; field.value='192.168.1.4'; awScrim.on.input({target:field}); assert.equal(awScrim.fields.awErr.textContent,"Your provider shares one address between many homes. Calls from outside can't come in."); field.value='203.0.113.7'; awScrim.on.input({target:field}); assert.equal(awScrim.fields.awErr.textContent,'');
 }
 // 9. The help for the router: the values that go into the rule, each to copy, another port while it is closed, and Done.
 {
  words(awScrim,'One rule in your router','Open 192.168.1.1','Look for “Port forwarding”','Name|Away','Protocol|TCP','Port outside|28431','Port inside|28431','Goes to (this PC)|192.0.2.20','Always give this PC the same address','Save it, then type your internet address here','Turn off Wi-Fi on your phone and tap this PC.','Done');
  assert.deepEqual([...awScrim.innerHTML.matchAll(/data-aw="copy" data-v="([^"]+)"/g)].map(m=>m[1]),['Away','28431','28431','192.0.2.20']); await press(awScrim,'copy',{v:'28431'}); assert.deepEqual(copied,['28431']);
  await press(awScrim,'router_page'); assert.deepEqual(asked.at(-1),{action:'router_page'},'the window names no address');
  awScrim.fields.awAddr.value='203.0.113.9'; await press(awScrim,'port'); assert.deepEqual([awScrim.focused,awScrim.fields.awAddr.value],['awPort','203.0.113.9']); awScrim.fields.awPort.value='23456';
  engine=j=>({...closed,port:j.port||23456,address:j.address||closed.address}); await press(awScrim,'port_save'); assert.deepEqual(asked.at(-1),{action:'port',port:23456}); words(awScrim,'Port outside|23456');
  await press(awScrim,'done'); assert.deepEqual(asked.slice(-2),[{action:'address',address:'203.0.113.9'},{action:'rule_made'}]); assert.ok(!awScrim.cls.has('on'));
  // An address that can't work keeps the help open, and no rule counts as made.
  engine=j=>{ if(j.action==='address') throw Object.assign(new Error('shared'),{status:409}); return closed; }; await press(awTop,'help'); awScrim.fields.awAddr.value='10.0.0.1'; const n=asked.length; await press(awScrim,'done'); assert.equal(asked.length,n+1); assert.ok(awScrim.cls.has('on') && awScrim.fields.awErr.textContent==='shared');
  // From the help to a name and back. Esc closes.
  engine=()=>({...closed,name:'my-pc.example.net'}); await press(awScrim,'name'); words(awScrim,'Address from outside'); await press(awScrim,'save'); words(awScrim,'One rule in your router','From outside this PC is found as my-pc.example.net.'); let stopped=false; awScrim.on.keydown({key:'Escape',target:{},stopPropagation:()=>stopped=true}); assert.ok(stopped && !awScrim.cls.has('on'));
  state(open); call('awShow','help'); assert.ok(!awScrim.innerHTML.includes('data-aw="port"'),'no other port while it is open'); state({...closed,home:null,router:null}); call('awShow','help'); words(awScrim,'This PC is in no network'); assert.ok(!awScrim.innerHTML.includes('router_page'));
 }
 // 10. Nothing that a phone or a file says can become a part of the page, and every element the code asks for is there once.
 {
  const bad='<img src=x onerror=1>'; context.DV.devs=[phone({name:bad})]; const s={...open,name:bad,address:bad,notice:bad,home:bad,home_changed:true,router:bad,last_use:{pairing:'p1',at:1}};
  for(const h of [call('awCard',s,context.DV.devs),call('awCard',{...s,open:false},context.DV.devs),call('awHomeCard',s,context.DV.devs),call('awNameDlg',s,'name'),call('awNameDlg',s,'address'),call('awHelpDlg',s,true)]) assert.ok(!h.includes('<img'),h);
  for(const id of ['awTop','awHome','awScrim','awAsk']) assert.equal(html.split(`id="${id}"`).length,2,id);
 }
 // 11. The question of a phone. It names the phone, waits for an answer, and goes when the phone stops asking.
 {
  const ask={pairing_id:'p1',number:'1'.repeat(32),name:'My phone',system:'ios',short_id:'AB34'}, tap=async v=>awAsk.on.click({target:{closest:()=>({dataset:{ask:v}})}}), later=()=>{ context.AWT=1; run('AW.asked -= 1000'); };
  context.DV.devs=[phone({allow:[]})]; state(closed); assert.ok(awAsk.hidden); state({...closed,ask}); assert.ok(!awAsk.hidden && awAsk.cls.has('on'));
  words(awAsk,'Let My phone in from outside?',"It can then open this PC's shared folder from anywhere, while Away is open.","Don't allow",'Allow'); assert.ok(!text(awAsk.innerHTML).includes('AB34'));
  // It comes up by itself: a click in the first moment was meant for something else. Then exactly one answer goes to the engine, for exactly this question.
  const n=asked.length; await tap('yes'); assert.equal(asked.length,n); later(); engine=()=>closed; await tap('yes'); assert.deepEqual(asked.at(-1),{action:'answer',pairing_id:'p1',number:'1'.repeat(32),yes:true}); assert.ok(!awAsk.cls.has('on') && went.at(-1)==='trust');
  // Another look at the same question draws nothing new. Another question does, and Esc means no.
  state({...closed,ask}); const drawn=awAsk.drawn; state({...closed,ask,left:1}); assert.equal(awAsk.drawn,drawn); state({...closed,ask:{...ask,number:'2'.repeat(32)}}); assert.equal(awAsk.drawn,drawn+1);
  later(); awAsk.on.keydown({key:'Escape',stopPropagation(){}}); await 0; assert.deepEqual(asked.at(-1),{action:'answer',pairing_id:'p1',number:'2'.repeat(32),yes:false}); state(closed); assert.ok(!awAsk.cls.has('on')); context.later(); assert.ok(awAsk.hidden && awAsk.innerHTML==='');
  // Two phones with one name are told apart, and a name can't become a part of the page.
  context.DV.devs=[phone(),phone({pairing_id:'p2'})]; state({...closed,ask}); words(awAsk,'Let My phone (ID AB34) in from outside?'); state(closed); state({...closed,ask:{...ask,name:'<img src=x>'}}); assert.ok(!awAsk.innerHTML.includes('<img'));
 }
 console.log('Away in the window: 12 of 12.');
})().catch(e=>{ console.error(e); process.exit(1); });
