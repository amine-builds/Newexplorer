// Run from the repository root with node Scripts/test_file_batches.cjs.
// Real request planning, mock device and dialogs. Never sends network requests.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const crypto = require('node:crypto');
const vm = require('node:vm');
const source = fs.readFileSync(process.argv[2] || 'Companion/ui/app.js', 'utf8').replace(/\r\n/g,'\n');
function part(first, next) {
 const a=source.indexOf(first), b=source.indexOf(next,a+first.length);
 assert.ok(a>=0 && b>a,first);
 return source.slice(a,b);
}
const snippet=[
 part('class ApiError','const phone =')+'const phone = p => "/api/iphone" + p;',
 part('const FI =','const fiParent ='),
 part('function fiInvalidate()', 'async function loadRoots()'),
 part('async function fiLoad(', 'fiBack.onclick ='),
 part('async function fiDelete(', 'fiList.addEventListener("contextmenu"'),
 part('async function uploadFiles(', 'async function startFiles(')
].join('\n');
const mocks = `
let switchRoot, confirmCount=0, calls=[], change=null, failure=false;
const fiRoot={value:'B',addEventListener:(_,fn)=>{switchRoot=fn}};
const noop=()=>{}, anim=()=>({finished:Promise.resolve()}), fiList={getAnimations:()=>[]},
  fiSelUI=noop,toast=noop, sfx=noop, removeItem=noop, phoneOk=()=>true, phoneFail=noop, cur='home',
  $$=()=>[],setTimeout=noop,fiSearch={value:''},UIS={},persist=noop,fiCrumbsHTML=noop,
  fiEntry=x=>x,sortItems=x=>x,fiRender=items=>{FI.view=items};
async function confirmDlg(){ confirmCount++; return true; }
async function fetch(path,init){
 if (path.includes('/files/list?')){ if(failure)throw Error('synthetic listing failure'); }
 else { calls.push([init.method,decodeURIComponent(path.split('?')[1].split('&job=')[0])]);
   if(calls.length===1 && change)change(); }
 return {ok:true,headers:{get:()=> 'application/json'},json:async()=>({entries:[]})};
}
`;
const tests=`
async function run(label) {
 Object.assign(FI,{root:"A",path:"/chosen",items:[],view:[],ready:true,scope:"approved"});
 const a={name:"a",path:"/chosen/a",size:11,version:"rev1"},b={name:"b",path:"/chosen/b",size:42,version:"rev2"};
 switch(label) {
  case 'duplicate': await uploadFiles([a,{...a,size:88}]);break;
  case 'navigate': change=()=>{FI.path='/other'}; await uploadFiles([a,b]);break;
  case 'delete': FI.view=[a,b];change=()=>{FI.root='B'};await fiDelete([a,b]);break;
  case 'failed-list': FI.items=FI.view=[a];failure=true;switchRoot();await new Promise(resolve=>tick(resolve));await fiDelete(FI.view);break;
  case 'existing-control': FI.items=[a];await uploadFiles([a]);break;
  case 'unchanged-control': await uploadFiles([a,b]);break;
 }
 return {label,confirmCount,calls};
}`;
(async()=>{
 for(const label of ['duplicate','navigate','delete','failed-list','existing-control','unchanged-control']){
   const context={tick:setImmediate,label,crypto,URLSearchParams};
   const outcome=await vm.runInNewContext(mocks+'\n'+snippet+'\n'+tests+'\nrun(label)',context);
   const calls=outcome.calls.map(([method,args])=>({method,...Object.fromEntries(new URLSearchParams(args))}));
   const paths=Array.from(calls,c=>c.path);
   assert.ok(calls.every(c=>c.root==='A'));
   if(label==='failed-list') assert.equal(calls.length,0);
   else if(label==='delete') {
     assert.deepEqual(paths,['/chosen/a','/chosen/b']);
     assert.ok(calls.every(c=>c.method==='DELETE' && c.version));
   } else if(label==='existing-control') {
     assert.equal(outcome.confirmCount,1);
     assert.equal(calls[0].version,'rev1');
     assert.equal(calls[0].overwrite,'1');
   } else {
     assert.deepEqual(paths,['/chosen/a',label==='duplicate'?'/chosen/a (2)':'/chosen/b']);
     assert.ok(calls.every(c=>c.method==='PUT' && c.overwrite==='0' && c.scope==='approved'));
   }
   console.log('PASS',label,paths);
 }
})().catch(e=>{console.error(e);process.exitCode=1});
