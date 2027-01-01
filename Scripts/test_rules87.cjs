// Run from the repository root with node Scripts/test_rules87.cjs.
// Build 87: the folders of a device and its levels in the window. Real window code, an engine that is made up.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const source = fs.readFileSync(process.argv[2] || 'Companion/ui/app.js', 'utf8').replace(/\r\n/g,'\n');
function part(first, next) {
 const a=source.indexOf(first), b=source.indexOf(next,a+first.length);
 assert.ok(a>=0 && b>a,first); return source.slice(a,b);
}
const said=[], asked=[]; let answer={}, picked=null, drawn=0;
const handlers={};
const context=vm.createContext({console,Date,Math,JSON,CSS:{escape:s=>s},
 CONN_ICON:{usb:'',wifi:''}, api:async(path,init)=>{ asked.push(init&&init.json); if(answer instanceof Error) throw answer; return answer; },
 toast:(kind,text)=>said.push(kind+': '+text), sfx:()=>{}, fail:(e,what)=>said.push('red: '+what), trustLoad:()=>{}, trustRender:()=>{ drawn++; }, closeViewer:()=>{}, vItem:null, vFiles:null,
 pickFolder:async title=>{ said.push('asks: '+title); return picked; }, trustRunning:()=>false, confirmDlg:async()=>true, go:()=>{},
 dvPage:{querySelector:()=>null,addEventListener:(k,f)=>{handlers[k]=f;}}, $:()=>null, dvDraw:()=>{ drawn++; },
 DV:{write:'',level:{},devs:[],sel:'p1',busy:false,parts:[],asked:{}}, ST:{away:{built:true},allow_shared_webdav:false}, awDraw:()=>{},
});
const run=code=>vm.runInContext(code,context);
run(part('/* The drawings are ours','function dvDraw() {'));
run(part('function awState() {','/* The same words as the engine'));
run(part('dvPage.addEventListener("click"','/* Text: Copy takes it only once'));
run('function esc(s) { return String(s).replace(/[&<>"]/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", \'"\': "&quot;" }[c])); }');
const call=(name,...args)=>{ context.args=args; return run(`${name}(...args)`); };
const text=h=>h.replace(/<svg[\s\S]*?<\/svg>/g,'').replace(/<[^>]+>/g,'|').replace(/\|+/g,'|');
const place=(id,name,level,more={})=>({id,name,level,counts:level,shared:id==='shared',path:'D:\\'+name,there:true,...more});
const device=(more={})=>({pairing_id:'p1',name:'My phone',system:'ios',shape:'plain',state:'approved',connected:false,allow:['away'],away_key:true,last:{},rules:{outside:false,places:[place('shared','Shared','all')]},...more});
const parts=d=>Object.fromEntries(call('dvParts',d,'',false).map(p=>[p[0],p[1]]));
const pressed=h=>[...h.matchAll(/data-level="(\w+)"(?: data-place="([^"]*)")? aria-pressed="true"/g)].map(m=>[m[2],m[1]].filter(Boolean).join(' '));
const click=async(data,pressedNow='false')=>{ await handlers.click({target:{closest:()=>({dataset:data,getAttribute:()=>pressedNow,disabled:false})}}); await new Promise(r=>setImmediate(r)); };
(async()=>{
// 1. A new device: the choice is in the question, looking is set already, and Approve sends what was chosen.
{
 const d=device({state:'pending',code:'482 913',rules:null}); context.DV.devs=[d];
 assert.deepEqual(pressed(parts(d).ask),['look']);
 await click({act:'approve'}); assert.deepEqual({...asked.pop()},{action:'approve',pairing_id:'p1',level:'look'});
 await click({act:'pick',level:'add'}); assert.equal(asked.length,0,'nothing is asked before Approve');
 assert.deepEqual(pressed(parts(d).ask),['add']);
 await click({act:'approve'}); assert.equal(asked.pop().level,'add');
 // Another device that asks begins with looking again.
 assert.deepEqual(pressed(parts(device({pairing_id:'p2',state:'pending',rules:null})).ask),['look']);
 await click({act:'decline'}); assert.ok(!('level' in asked.pop()));
}
// 2. The page: every folder with its level, a missing one in grey, and what counts when two lie in each other.
{
 const d=device({rules:{outside:false,places:[place('shared','Shared','all'),place('a1','Photos','look'),place('b2','<b>Old</b>','add',{there:false}),place('c3','Inside','all',{counts:'look'})]}}), h=parts(d).rules;
 assert.deepEqual(pressed(h),['shared all','a1 look','b2 add','c3 all']);
 assert.ok(text(h).includes('Not there now') && (h.match(/dvplace off/g)||[]).length===1 && !h.includes('<b>Old'));
 assert.equal((text(h).match(/Look and copy counts/g)||[]).length,1);
 assert.ok(!h.includes('place-shared'),'the shared folder is there');
 assert.ok(parts(device({rules:{outside:false,places:[]}})).rules.includes('place-shared'));
 assert.ok(text(parts(device({system:'android',rules:{outside:false,places:[]}})).rules).includes('This phone opens no folder on this PC.'));
 // A device that isn't here has them too. One whose trust has ended has none.
 assert.ok(!('rules' in parts(device({state:'revoked',rules:null}))));
 assert.ok(!h.includes('shared password')); context.ST.allow_shared_webdav=true; assert.ok(parts(d).rules.includes('shared password')); context.ST.allow_shared_webdav=false;
}
// 3. Changing it: one request for each tap, and none for the level that is set.
{
 context.DV.devs=[device()];
 await click({act:'level',level:'look',place:'shared'}); assert.deepEqual({...asked.pop()},{pairing_id:'p1',place:'shared',action:'place-level',level:'look'});
 await click({act:'level',level:'all',place:'shared'},'true'); assert.equal(asked.length,0);
 await click({act:'place-remove',place:'a1'}); assert.equal(asked.pop().action,'place-remove');
 picked=null; await click({act:'place-add'}); assert.equal(asked.length,0,'no folder chosen');
 picked='D:\\Plans'; await click({act:'place-add'}); const j=asked.pop(); assert.deepEqual([j.action,j.folder,j.level],['place-add','D:\\Plans','look']);
 await click({act:'place-shared'}); const k=asked.pop(); assert.ok(k.action==='place-add' && !('folder' in k) && k.level==='look');
 answer=new Error('no'); await click({act:'place-remove',place:'a1'}); assert.equal(said.pop(),"red: Couldn't change the folders"); asked.pop(); assert.equal(context.DV.busy,false); answer={};
}
// 4. Outside: one switch, only for a device that gets in from outside at all.
{
 assert.ok(!/data-outside checked/.test(parts(device()).change));
 assert.ok(/data-outside checked/.test(parts(device({rules:{outside:true,places:[]}})).change));
 assert.ok(!('change' in parts(device({allow:[]}))));
 const box={dataset:{outside:''},checked:true}; await handlers.change({target:box}); assert.deepEqual({...asked.pop()},{action:'outside',on:true,pairing_id:'p1'});
 answer=new Error('no'); await handlers.change({target:box}); assert.equal(box.checked,false,'the switch goes back'); asked.pop(); answer={};
 const word={dataset:{word:'clipboard'},checked:false}; await handlers.change({target:word}); assert.deepEqual({...asked.pop()},{action:'deny',word:'clipboard',pairing_id:'p1'});
}
// 5. The other direction: what this PC may do on the iPhone. The iPhone says it, and here the same is grey.
{
 const calls=[], words=[], roots={level:'look',roots:[{id:'app_files',title:'App files'},{id:'icloud_drive',title:'iCloud'}]}; let reply=null, asks=0;
 const noop=()=>{}, button=()=>({disabled:false,title:''});
 const box=vm.createContext({console,Math,Set,Map,URLSearchParams,JSON,q:encodeURIComponent,esc:s=>String(s),crypto:{randomUUID:()=>'0-0'},
  phoneOk:()=>true,phoneLinked:()=>true,toast:(k,t)=>words.push(k+': '+t),sfx:noop,anim:()=>({finished:Promise.resolve()}),clearListingRetry:noop,listingFailed:()=>false,
  phoneFail:(e,what)=>words.push('red: '+what),fiCrumbsHTML:noop,persist:noop,closeViewer:noop,fiRefresh:noop,sortItems:x=>x,fiSort:()=>'name',fiEntry:x=>x,fiJoin:(a,b)=>a+b,fiSelItems:()=>[],
  UIS:{},vFiles:null,fiSel:{},fiSave:button(),fiZip:button(),fiNew:button(),fiUp:button(),fiSearch:{value:''},fiRoot:{},fiList:{getAnimations:()=>[]},fiRender:noop,
  ApiError:class extends Error{constructor(s,m){super(m);this.status=s;}},phone:p=>p,confirmDlg:async()=>{asks++;return true;},
  listingRead:async path=>{ const r=reply?reply(path):roots; if(r instanceof Error) throw r; return r; },api:async path=>{calls.push(decodeURIComponent(path));return {};}});
 const go=code=>vm.runInContext(code,box);
 go(part('const MB =','function paneMenu(')); go(part('const FI =','const VIEW_IMG =')); go(part('function fiInvalidate(','function fiCrumbsHTML(')); go(part('async function fiLoad(','const fiRefresh ='));
 go(part('function fiSelUI(','let fiAnchor')); go(part('async function uploadFiles(','async function startFiles('));
 const list=level=>({scope:'S',level,entries:[{name:'a.txt',version:'v1'}]});
 // An app before this build says no level, and everything stays as it was. A word that isn't known gives no more than looking.
 for (const [said,may] of [[undefined,'all'],['add','add'],['look','look'],['print','look']]) { box.r={level:said}; go('fiLevel(r)'); assert.equal(go('FI.level'),may); }
 box.r={error:'x'}; go('FI.level="look"; fiLevel(r)'); assert.equal(go('FI.level'),'look');
 assert.equal(go('MB("a","A")'),'<button role="menuitem" data-a="a" class="">A</button>');
 assert.ok(/disabled title="On this iPhone, this PC may only look and copy\."/.test(go('MB("rename","Rename","",fiNo("all"))')));
 // Looking: nothing is sent, and nothing can be added.
 reply=()=>roots; assert.equal(await go('loadRoots()'),true); assert.equal(go('FI.root'),'app_files');
 reply=()=>list('look'); await go('fiLoad("/",1,false)'); go('fiSelUI()'); assert.ok(go('fiNew.disabled && fiUp.disabled')); assert.ok(go('fiUp.title').includes('only look'));
 const files=[{name:'a.txt',size:1}]; box.files=files; await go('uploadFiles(files)'); assert.equal(calls.length,0); assert.ok(words.pop().startsWith('warn: On this iPhone'));
 // Adding: a name that is there isn't asked about, both stay.
 reply=()=>list('add'); await go('fiLoad("/",1,false)'); go('fiSelUI()'); assert.ok(!go('fiNew.disabled')); assert.equal(go('fiUp.title'),'');
 assert.equal(go('fiNo("add")'),''); assert.ok(go('fiNo("all")').includes('look, copy and add'));
 await go('uploadFiles(files)'); let sent=calls.pop(); assert.ok(sent.includes('a (2).txt') && sent.includes('overwrite=0') && asks===0,sent);
 reply=()=>list('all'); await go('fiLoad("/",1,false)'); await go('uploadFiles(files)'); sent=calls.pop(); assert.ok(sent.includes('overwrite=1') && asks===1,sent);
 // The place was closed meanwhile: the next one is opened, without going round in circles.
 let lists=0; roots.roots.shift(); roots.level='look';
 reply=path=>{ if(path.includes('/roots')) return roots; lists++; return path.includes('app_files')?new box.ApiError(403,'closed'):list('look'); };
 await go('fiLoad("/",1,false)'); assert.equal(go('FI.root'),'icloud_drive'); assert.equal(lists,2); assert.equal(go('FI.ready'),true);
 reply=path=>{ if(path.includes('/roots')) return roots; lists++; return new box.ApiError(403,'closed'); };
 await go('fiLoad("/",1,false)'); assert.equal(lists,3,'the same place again: it stops');
}
console.log('Folders of a device in the window: 5 of 5.');
})().catch(e=>{ console.error(e); process.exit(1); });
