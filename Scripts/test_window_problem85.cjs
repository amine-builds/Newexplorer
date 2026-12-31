// Run from the repository root with node Scripts/test_window_problem85.cjs.
// Build 85: an error in the window leaves one line with numbers and known words. Real window code, a page and an engine that are made up.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const source = fs.readFileSync(process.argv[2] || 'Companion/ui/app.js', 'utf8').replace(/\r\n/g,'\n');
function part(first, next) {
 const a=source.indexOf(first), b=source.indexOf(next,a+first.length);
 assert.ok(a>=0 && b>a,first);
 // The same line numbers as in the real file.
 return '\n'.repeat(source.slice(0,a).split('\n').length-1)+source.slice(a,b);
}
const line=text=>source.slice(0,source.indexOf(text)).split('\n').length;
function page(answer) {
 const sent=[],said=[],listeners={},timers=[];
 let now=1_800_000_000_000;
 class Clock extends Date { static now(){return now;} }
 const context=vm.createContext({
  Date:Clock,ST:null,console,said,
  addEventListener:(name,fn)=>listeners[name]=fn,
  setTimeout:(fn,ms)=>{timers.push({fn,ms});return timers.length},
  fetch:async(path,init)=>{
   if(path==='/_nx_ui/problem'){ if(answer.engineGone){answer.engineGone--;throw new TypeError('Failed to fetch');} sent.push(JSON.parse(init.body));return {ok:true}; }
   if(answer.silent)throw new TypeError('Failed to fetch');
   return {ok:false,status:answer.status,text:async()=>answer.text,headers:{get:()=>'text/plain'}};
  },
 });
 const run=(code,name='http://127.0.0.1:8765/app/app.js')=>vm.runInContext(code,context,{filename:name});
 run(part('/* ================= PROBLEMS','/* ================= ENGINE'));run(part('class ApiError extends','/* ================= SETTINGS STORE'));
 run('const toast=(kind,text)=>said.push(kind+": "+text),sfx=()=>{};');
 run(part('// words: what the screen says','/* ================= SIDEBAR'));
 return {sent,said,listeners,timers,run,context,pass:ms=>now+=ms};
}
const settle=()=>new Promise(r=>setImmediate(r));
const tests={
 async 'a refused rename says what, the number and the lines, and nothing of the name'(){
  const p=page({status:409,text:'There\'s already an item called “Holiday.jpg” here.'});
  await p.run('\n\n\n\nasync function renamed(){ try { await api("/_nx_ui/pc/rename?path=C%3A%5CHoliday.jpg",{method:"POST",json:{name:"Holiday.jpg"}}); }\ncatch (e) { fail(e, "Couldn\'t rename"); } }\nrenamed();','http://127.0.0.1:8765/app/app.js?v=2');
  await settle();
  assert.deepEqual(p.said,['error: Couldn\'t rename: There\'s already an item called “Holiday.jpg” here.'],'the words on the screen stay as they are');
  assert.equal(p.sent.length,1);
  const {late_ms,...row}=p.sent[0];
  assert.deepEqual(row,{doing:'rename',place:'pc',error:'answer',status:409,src_line:5,msg_line:6});
  assert.ok(!JSON.stringify(p.sent).includes('oliday'));
 },
 async 'an error that nobody caught is written, with its line'(){
  const p=page({});
  const e=p.run('\n\nlet e;try{undefined.photo}catch(x){e=x}e;');
  p.listeners.error({error:e,message:e.message,lineno:3});
  p.pass(1500);
  p.listeners.unhandledrejection({reason:p.run('new RangeError("Holiday.jpg is too long")')});
  p.pass(1500);
  p.listeners.error({message:'ResizeObserver loop completed with undelivered notifications.',error:null,lineno:0});
  assert.equal(p.sent.length,2,'the browser\'s notice about sizes is no error');
  assert.equal(p.sent[0].error,'type_error');assert.equal(p.sent[0].src_line,3);assert.equal(p.sent[0].doing,'script');
  assert.equal(p.sent[1].error,'range_error');
  assert.ok(!JSON.stringify(p.sent).includes('oliday'));
 },
 async 'what a person stops, and a password typed again, is no error'(){
  const p=page({status:401,text:'no'});
  p.run('const stop=new Error("x");stop.name="AbortError";fail(stop,"y");');
  await p.run('api("/_nx_ui/pin",{method:"POST"}).catch(e=>fail(e,"","That PIN didn\'t work."))');
  await p.run('api("/_nx_ui/pc/archive/unlock",{method:"POST"}).catch(e=>why(e))');
  assert.equal(p.sent.length,0);
  assert.deepEqual(p.said,['error: That PIN didn\'t work.']);
 },
 async 'one a second and 200 a day'(){
  const p=page({});
  for(let i=0;i<1000;i++){p.run('fail(new Error("a"))');p.pass(400);}
  assert.equal(p.sent.length,200);
  p.pass(864e5);p.run('fail(new Error("a"))');assert.equal(p.sent.length,201);
  assert.equal(p.said.length,1001,'each message is still shown');
 },
 async 'the engine that was gone gets the line when it is back'(){
  const answer={silent:true,engineGone:2};
  const p=page(answer);
  await p.run('api("/_nx_ui/pc/list?path=Holiday").catch(e=>fail(e))');
  await settle();
  for(let i=0;i<2;i++){p.pass(5000);p.timers.shift().fn();await settle();}
  assert.equal(p.sent.length,1);
  assert.deepEqual([p.sent[0].doing,p.sent[0].status,p.sent[0].late_ms],['open_folder',0,10000]);
 },
 async 'every address of the window has its word'(){
  const p=page({});
  const known=new Set(fs.readFileSync('Companion/src/nxlog.rs','utf8').split('const WINDOW_DOING: &[&str] = &[')[1].split('];')[0].match(/"[a-z_]+"/g).map(w=>w.slice(1,-1)));
  const asked=[...source.matchAll(/\b(api|phone)\([`"']([^`"'?$]+)/g)].map(m=>(m[1]==='phone'?'/api/iphone':'')+m[2]);
  assert.ok(asked.length>50);
  for(const path of asked){
   const {doing}=p.run(`doingOf(${JSON.stringify(path)})`);
   assert.ok(doing!=='window'&&known.has(doing),`${path}: ${doing}`);
  }
  assert.deepEqual({...p.run('doingOf("/_nx_ui/pc/Holiday.jpg")')},{doing:'viewer',place:'pc'});
  assert.deepEqual({...p.run('doingOf("/elsewhere")')},{doing:'window',place:'window'});
 },
 async 'Compare folders says why it could not'(){
  const p=page({status:404,text:'This folder is gone.'}), panel={innerHTML:'Working…',kids:[],appendChild(one){this.kids.push(one)}};
  p.context.tlBody=panel;p.context.document={createElement:()=>({})};
  p.run('const realPath=()=>true,paneLabel=x=>x.name,openTool=()=>{};');
  p.run(part('async function compareFolders','async function findDuplicates'));
  await p.run('compareFolders({name:"Pane A",path:"A"},{name:"Pane B",path:"B"})');
  assert.deepEqual([panel.innerHTML,...panel.kids.map(k=>k.textContent)],['','This folder is gone.']);
  assert.deepEqual([p.sent[0].doing,p.sent[0].status],['compare',404],'the answer of the PC, not an error of the window');
 },
 async 'nothing in the file takes the name of a function that says or writes an error'(){
  for(const name of ['why','fail','problem','api','toast']){
   const again=[...source.matchAll(new RegExp(`(?:\\b(?:const|let|var|function)\\s+${name}\\b|\\b(?:const|let|var)\\s[^;\\n]*?,\\s*${name}\\s*=[^=])`,'g'))].map(m=>source.slice(0,m.index).split('\n').length);
   assert.equal(again.length,1,`${name}: ${again}`);
  }
 },
 async 'the real file: a line that is known gives its number'(){
  const p=page({});
  // fail() is called from a line of the real file.
  assert.ok(line('function why(e, doing)')>0);
  assert.equal(p.run('linesOf("Error: x\\n    at api (http://127.0.0.1:8765/app/app.js:43:9)\\n    at async HTMLElement.onclick (http://127.0.0.1:8765/app/app.js:1460:5)")'),1460);
  assert.equal(p.run('linesOf("Error: Holiday\\n    at https://elsewhere/other.js:5:1")'),0);
 },
};
(async()=>{let bad=0;for(const [name,test] of Object.entries(tests)){try{await test();console.log('ok   '+name)}catch(e){bad++;console.log('FAIL '+name+'\n'+e.stack)}}process.exit(bad?1:0)})();
