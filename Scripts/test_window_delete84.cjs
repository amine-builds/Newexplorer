// Run from the repository root with node Scripts/test_window_delete84.cjs.
// Build 84: the window's Delete. Real window code, mock dialogs and engine. Never sends network requests.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const source = fs.readFileSync(process.argv[2] || 'Companion/ui/app.js', 'utf8').replace(/\r\n/g,'\n');
function part(first, next) {
 const a=source.indexOf(first), b=source.indexOf(next,a+first.length);
 assert.ok(a>=0 && b>a,first);
 return source.slice(a,b);
}
const snippet=[
 part('function toastWhile(','const scrim ='),
 part('async function del(','function removeItem('),
 part('function showDuplicates(','/* ===== Build 63: selecting several items =====')
].join('\n');
const mocks=`
const calls=[],dialogs=[],errors=[],said=[],removed=[],refreshed=[],texts={textContent:''};
const toastEl={querySelector:()=>texts,classList:{remove:()=>said.push('')}};let toastT=0;
const clearTimeout=t=>{if(t)t.fn=null};
const setTimeout=(fn,ms)=>{const t={fn};if(ms===340)fn();else timers.push(t);return t};
const timers=[],toast=(kind,text)=>{texts.textContent=text;said.push(text)},sfx=()=>{},fail=(e,what)=>errors.push(what+': '+e.message);
const removeItem=n=>removed.push(n.it.path),realPath=p=>!!p.path,itemOf=(p,n)=>n.it,refresh=p=>refreshed.push(p.path),refreshOthers=()=>{};
const esc=x=>x,ext=x=>x,badgeHTML=()=>'',fmtSize=x=>x,fmtDate=x=>x,paneLabel=()=>'Files',openTool=()=>{},P=[];
async function confirmDlg(title,text,yes,no,careful){dialogs.push({title,text,yes,no});if(!!careful!==(yes==='Delete for good'))throw Error('Enter means No only for Delete for good');return yes==='Delete'||yes==='Move'||(yes==='Delete for good'&&plan.yes);}
async function api(path,opt){
 assertSame(path,'/_nx_ui/pc/delete');assertSame(opt.method,'POST');
 calls.push(opt.json);timers.splice(0).forEach(t=>t.fn&&t.fn());
 if(plan.breaks===calls.length)throw Error('no answer');
 const items=opt.json.paths.map(p=>{const a=(opt.json.permanent?plan.second:plan.first)[p]||(opt.json.permanent?'deleted':'in_bin');const [result,reason]=a.split(' ');return reason?{path:p,result,reason}:{path:p,result}});
 return {ok:true,deleted:items.filter(i=>i.result==='in_bin'||i.result==='deleted').length,items};
}
let boxes=[];const buttons={},tlActs={},tlBody={};
const $=id=>buttons[id]??={};
const $$=(what,root)=>root===tlBody?boxes:rows;
let rows=[];
const thing=name=>({name,path:'C:\\\\t\\\\'+name});
`;
const run=async(plan,code)=>vm.runInNewContext(`${mocks}\n${snippet}\n(async()=>{${code}\nreturn {calls,dialogs,errors,said,removed,refreshed,boxes:boxes.map(b=>({checked:b.checked,disabled:b.disabled}))}})()`,{plan:{first:{},second:{},yes:false,breaks:0,...plan},assertSame:assert.equal});
const plain=x=>JSON.parse(JSON.stringify(x));
const at=n=>'C:\\t\\'+n;
const pane=names=>`const p={path:'C:\\\\t',view:[],el:{},body:{}};const items=${JSON.stringify(names)}.map(thing);rows=items.map(it=>({it}));await del(p,items,PERMANENT);`;
const del=(names,permanent=false)=>pane(names).replace('PERMANENT',String(permanent));
const bin='Moving to the Recycle Bin. Leave the PC on.';
// The real question with a clock of its own: the page around it is made up.
const question=part('const scrim =','function fail(');
const tests={
 async 'a question that follows at once stays on the screen'(){
  const r=await vm.runInNewContext(`
   let now=0,timers=[],focus='';const setTimeout=(fn,ms)=>{const t={fn,at:now+ms};timers.push(t);return t},clearTimeout=t=>{timers=timers.filter(x=>x!==t)};
   const pass=ms=>{now+=ms;const due=timers.filter(t=>t.at<=now);timers=timers.filter(t=>t.at>now);due.forEach(t=>t.fn())};
   const requestAnimationFrame=fn=>fn(),document={addEventListener(){},removeEventListener(){}},ws={},els={};
   const $=id=>els[id]??={id,hidden:true,textContent:'Cancel',style:{},classList:{on:false,add(){this.on=true},remove(){this.on=false}},focus(){focus=id}};
   ${question}
   (async()=>{
    const out=[];
    for(const after of [0,60,219,220,1000]){
     const first=confirmDlg('Delete?','','Delete');$('#dlgYes').onclick();await first;pass(after);
     let answer='none';confirmDlg('For good?','','Delete for good','Cancel',true).then(v=>answer=v);
     pass(5000);out.push([after,!scrim.hidden&&scrim.classList.on,$('#dlgT').textContent,focus]);
     $('#dlgYes').onclick({detail:2});await null;await null;out.at(-1).push(answer);
     $(after?'#dlgYes':'#dlgNo').onclick({detail:1});await null;await null;out.at(-1).push(answer);pass(220);out.at(-1).push(scrim.hidden);
    }
    return out;
   })()`,{});
  assert.deepEqual(plain(r),[0,60,219,220,1000].map(after=>[after,true,'For good?','#dlgNo','none',after>0,true]));
 },
 async 'everything goes into the bin'(){
  const r=plain(await run({},del(['a','b'])));
  assert.deepEqual(r.calls,[{paths:[at('a'),at('b')],permanent:false}]);
  assert.deepEqual(r.removed,[at('a'),at('b')]);
  assert.equal(r.dialogs.length,1);
  assert.deepEqual(r.said,[bin,''],'it says what it does while it runs, and no longer');
 },
 async 'mixed answers, and Yes'(){
  const first={[at('film')]:'stayed too_large_or_off',[at('busy')]:'stayed in_use',[at('net')]:'stayed no_bin',[at('odd')]:'unclear'};
  const r=plain(await run({first,yes:true},del(['a','film','busy','net','odd'])));
  assert.equal(r.dialogs.filter(d=>d.yes==='Delete for good').length,1,'one question for all of them');
  assert.deepEqual(r.dialogs[1],{title:"2 items can't go to the Recycle Bin",text:"Delete them for good? You can't restore them.",yes:'Delete for good',no:'Cancel'});
  assert.deepEqual(r.calls[1],{paths:[at('film'),at('net')],permanent:true},'exactly the refused ones');
  assert.equal(r.calls.length,2);
  assert.deepEqual(r.removed,[at('a'),at('film'),at('net')]);
  assert.equal(r.dialogs[2].title,'Not everything was deleted');
  assert.match(r.dialogs[2].text,/^“busy”: It is open in a program\.\n“odd”: It isn't clear/);
 },
 async 'one too large, and Cancel'(){
  const r=plain(await run({first:{[at('Videos')]:'stayed too_large_or_off'}},del(['Videos'])));
  assert.deepEqual(r.dialogs[1],{title:"“Videos” doesn't fit into the Recycle Bin",text:"Delete it for good? You can't restore it.",yes:'Delete for good',no:'Cancel'});
  assert.equal(r.calls.length,1,'Cancel sends nothing');
  assert.equal(r.dialogs.length,2);
  assert.deepEqual(r.removed,[]);
 },
 async 'one without a bin'(){
  const r=plain(await run({first:{[at('Videos')]:'stayed no_bin'}},del(['Videos'])));
  assert.equal(r.dialogs[1].title,'There is no Recycle Bin for “Videos”');
 },
 async 'no question for any other reason'(){
  for(const why of ['stayed in_use','stayed path_too_long','stayed twin_gone','stayed closing','stayed other','unclear','something new']){
   const r=plain(await run({first:{[at('x')]:why},yes:true},del(['x'])));
   assert.equal(r.calls.length,1,why);
   assert.ok(r.dialogs.every(d=>d.yes!=='Delete for good'),why);
   assert.equal(r.dialogs.length,2,'and what has stayed is named');
   assert.equal(r.dialogs[1].no,null);
   assert.deepEqual(r.removed,[]);
   assert.ok(r.refreshed.includes('C:\\t'));
  }
 },
 async 'the second answer is mixed too'(){
  const both='stayed too_large_or_off';
  const r=plain(await run({first:{[at('a')]:both,[at('b')]:both},second:{[at('b')]:'stayed in_use'},yes:true},del(['a','b'])));
  assert.deepEqual(r.removed,[at('a')]);
  assert.equal(r.calls.length,2);
  assert.deepEqual(r.dialogs[2],{title:"“b” wasn't deleted",text:'It is open in a program.',yes:'OK',no:null});
 },
 async 'Shift and Delete asks no second time'(){
  const r=plain(await run({second:{[at('b')]:'stayed no_bin'},yes:true},del(['a','b'],true)));
  assert.deepEqual(r.calls,[{paths:[at('a'),at('b')],permanent:true}]);
  assert.equal(r.dialogs[0].text,"It's deleted for good. You can't restore it.");
  assert.ok(r.dialogs.every(d=>d.yes!=='Delete for good'));
  assert.deepEqual(r.said,[]);
 },
 async 'no answer at all'(){
  const r=plain(await run({breaks:1,yes:true},del(['a','b'])));
  assert.equal(r.calls.length,1);
  assert.deepEqual(r.errors,["Couldn't delete: no answer"]);
  assert.deepEqual(r.removed,[]);
  assert.deepEqual(r.refreshed,['C:\\t']);
 },
 async 'many go in several requests, and nothing is sent after a lost answer'(){
  const names=Array.from({length:700},(_,i)=>'f'+i);
  const r=plain(await run({breaks:2,yes:true},del(names)));
  assert.deepEqual(r.calls.map(c=>c.paths.length),[300,300]);
  assert.equal(r.removed.length,300);
  assert.equal(r.dialogs[1].title,'Not everything was deleted');
  assert.match(r.dialogs[1].text,/\nAnd 392 more\.$/);
 },
 async 'duplicates name the copy that stays'(){
  const files=g=>['one','two','three'].map((n,i)=>({...{name:n,folder:'C:\\t'},path:at(g+n),mtime:100-i}));
  const groups=[{size:5,files:files('g')},{size:7,files:files('h')}];
  const box=(g,f,checked)=>({dataset:{g:String(g),f:String(f)},checked,disabled:false});
  // The third one was written three seconds before the search, the others at most two.
  const list=[box(0,0,false),box(0,1,true),box(0,2,true),box(1,0,false),box(1,1,true),box(1,2,false)];
  const code=`boxes=${JSON.stringify(list)}.map(b=>({...b,closest:()=>({classList:{add(){}}})}));
   showDuplicates({},{groups:${JSON.stringify(groups)},at:101,wasted:0});await $('#dpDel').onclick();`;
  const r=plain(await run({first:{[at('gthree')]:'stayed twin_gone',[at('htwo')]:'stayed too_large_or_off'},yes:true},code));
  assert.deepEqual(r.calls,[{paths:[at('gtwo'),at('gthree'),at('htwo')],permanent:false,twins:{
   [at('gtwo')]:[{path:at('gone'),size:5,mtime:0,own:0}],
   [at('gthree')]:[{path:at('gone'),size:5,mtime:0,own:98}],
   [at('htwo')]:[{path:at('hone'),size:7,mtime:0,own:0},{path:at('hthree'),size:7,mtime:98,own:0}],
  }}],'a date from the moment of the search shows nothing');
  assert.deepEqual(r.boxes.map(b=>b.disabled),[false,true,false,false,false,false],'only what is in the bin is struck out');
  assert.deepEqual(r.dialogs.map(d=>d.yes),['Move','OK'],'no question on this page');
  assert.equal(r.dialogs[1].text,"“three”: It's no longer the same as a copy that stays. Look for duplicates again.\n“two”: It doesn't fit into the Recycle Bin.");
 },
};
(async()=>{for(const [name,test] of Object.entries(tests)){await test();console.log('PASS',name)}})().catch(e=>{console.error(e);process.exitCode=1});
