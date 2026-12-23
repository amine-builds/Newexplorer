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
 'const ST=null;',
 part('class ApiError','const phone =')+'const phone = p => "/api/iphone" + p;',
 part('const FI =','const fiParent ='),
 part('async function listingRead(', 'function clearListingRetry('),
 part('function fiInvalidate(', 'async function loadRoots('),
 part('async function fiLoad(', 'fiBack.onclick ='),
 part('async function fiDelete(', 'fiList.addEventListener("contextmenu"'),
 part('async function uploadFiles(', 'async function startFiles(')
].join('\n');
const mocks = `
let vFiles=null, listingRetry=null, switchRoot, confirmCount=0, calls=[], change=null, failure=false;
const fiRoot={value:'B',addEventListener:(_,fn)=>{switchRoot=fn}};
const noop=()=>{}, anim=()=>({finished:Promise.resolve()}), fiList={getAnimations:()=>[]},
  clearListingRetry=noop,listingFailed=()=>false,fiSelUI=noop,toast=noop, sfx=noop, removeItem=noop, phoneLinked=()=>true, phoneOk=()=>true, phoneFail=noop, cur='home',
  $$=()=>[],setTimeout=noop,fiSearch={value:''},UIS={},persist=noop,fiCrumbsHTML=noop,
  fiEntry=x=>x,sortItems=x=>x,fiSort=()=>null,fiRender=items=>{FI.view=items};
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
   const context={tick:setImmediate,label,crypto,URLSearchParams,AbortSignal};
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
 await viewerAbortTests();
})().catch(e=>{console.error(e);process.exitCode=1});

// Build 75 (NX075-07): the photo viewer aborts what it was loading when another item opens or it closes, asks
// for the screen-size picture first, falls back to the whole photo on an older iPhone, and asks for the
// original only on "Load original". Real viewer code, mock window and engine.
async function viewerAbortTests() {
 const viewerCode = part('/* viewer: pictures as JPEG', '$("#vClose").onclick =');
 const viewerMocks = `
const phone = p => "/api/iphone" + p, q = encodeURIComponent, calls = [], pending = [];
class ApiError extends Error { constructor(status, message) { super(message); this.status = status; } }
const el = () => ({ hidden: true, disabled: false, textContent: "", classList: { add() {}, remove() {} }, focus() {}, style: {} });
const nodes = { "#viewer": el(), "#vName": el(), "#vFull": el(), "#vClose": el(),
  "#vBody": { clientWidth: 800, clientHeight: 600, kids: [], set innerHTML(v) { this.kids = []; }, get innerHTML() { return ""; },
    appendChild(n) { this.kids.push(n); n.isConnected = true; }, addEventListener() {} } };
const $ = (sel) => nodes[sel] || null;
const ST = null, FI = { root: "R" }, PH = {}, fileGuard = () => "";
const toast = () => {}, requestAnimationFrame = fn => fn();
let tid = 0; const timers = new Map();
const setTimeout = (fn, ms) => { if (!ms) { fn(); return 0; } timers.set(++tid, fn); return tid; };
const clearTimeout = id => { timers.delete(id); };
const runTimers = () => { const due = [...timers.values()]; timers.clear(); due.forEach(f => f()); };
let blobs = 0; const revoked = new Set();
const URL = { createObjectURL: () => "blob:" + (++blobs), revokeObjectURL(u) { revoked.add(u); } };
class Image { constructor() { this.style = {}; this.classList = { remove() {} }; } decode() { return Promise.resolve(); } remove() {} }
function api(path, opt) {
  calls.push({ path, signal: opt.signal });
  return new Promise((resolve, reject) => {
    pending.push({ path, resolve: () => resolve({ blob: async () => "bytes:" + path }), reject });
    if (opt.signal) opt.signal.addEventListener("abort", () => { const e = new Error("aborted"); e.name = "AbortError"; reject(e); });
  });
}
const settle = () => new Promise(r => tick(r));
`;
 const script = `
(async () => {
  const A = { id: "A", name: "a.heic" }, B = { id: "B", name: "b.heic" }, C = { id: "C", name: "c.heic" };
  openViewer(A);
  await settle();
  const first = calls.at(-1);
  if (!first.path.startsWith("/_nx_ui/iphone-photo-preview?id=A&max=2048")) throw Error("preview first: " + first.path);
  openViewer(B);
  await settle();
  if (!first.signal.aborted) throw Error("switching to another photo must abort the previous fetch");
  const second = calls.at(-1);
  if (!second.path.startsWith("/_nx_ui/iphone-photo-preview?id=B")) throw Error("B preview: " + second.path);
  if (calls.some(c => c.path.includes("iphone-photo?id=A"))) throw Error("an aborted preview must not fall back to the whole photo");
  pending.at(-1).resolve();
  await settle(); await settle();
  if (nodes["#vFull"].hidden) throw Error("Load original is offered once the preview shows");
  const before = calls.length;
  nodes["#vFull"].onclick();
  await settle();
  const full = calls.at(-1);
  if (calls.length !== before + 1 || full.path !== "/_nx_ui/iphone-photo?id=B&format=jpeg") throw Error("original on request: " + full.path);
  openViewer(C);
  await settle();
  if (!full.signal.aborted) throw Error("opening another photo aborts the original being loaded");
  const third = pending.at(-1);
  third.reject(new ApiError(501, "This iPhone sends whole photos only."));
  await settle(); await settle();
  const fallback = calls.at(-1);
  if (fallback.path !== "/_nx_ui/iphone-photo?id=C&format=jpeg") throw Error("older iPhone falls back: " + fallback.path);
  closeViewer();
  if (!fallback.signal.aborted) throw Error("closing the viewer aborts the fetch");
  runTimers();

  // Build 75 review (MED-08): reopening within the close's 200 ms keeps the new viewer and its picture.
  const F1 = { name: "1.jpg", entry: { path: "/1.jpg" } }, F2 = { name: "2.jpg", entry: { path: "/2.jpg" } };
  openViewer(null, F1); await settle();
  pending.at(-1).resolve(); await settle(); await settle();
  closeViewer();
  openViewer(null, F2); await settle();
  pending.at(-1).resolve(); await settle(); await settle();
  const shown = "blob:" + blobs;
  runTimers();
  if (nodes["#viewer"].hidden) throw Error("an earlier close must not hide the viewer opened after it");
  if (revoked.has(shown)) throw Error("an earlier close must not drop the new picture");

  // Closing while a picture is still on its way: it is dropped when it arrives, never kept.
  const F3 = { name: "3.jpg", entry: { path: "/3.jpg" } };
  openViewer(null, F3); await settle();
  pending.at(-1).resolve();
  closeViewer(); runTimers();
  await settle(); await settle(); await settle();
  for (let i = 1; i <= blobs; i++) if (!revoked.has("blob:" + i)) throw Error("blob left behind: blob:" + i);
  return calls.map(c => c.path.split("?")[0] + (c.signal.aborted ? " (aborted)" : ""));
})()`;
 const outcome = await vm.runInNewContext(viewerMocks + '\n' + viewerCode + '\n' + script, { tick: setImmediate, AbortController, document: { addEventListener() {} } });
 console.log('PASS viewer-abort', outcome);
}
