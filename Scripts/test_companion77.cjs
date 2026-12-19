// Production markup, CSS, listeners and navigation. Playwright intercepts every URL.
const fs = require('node:fs'), assert = require('node:assert/strict');
const { chromium } = require('playwright');
(async () => {
 const browser = await chromium.launch({channel:process.env.NX_BROWSER || 'msedge', headless:true});
 try {
 const page = await browser.newPage({viewport:{width:1440,height:800}});
 const errors = [];
 page.on('pageerror', e => errors.push(e.message));
 const ui = 'Companion/ui/';
 const script = fs.readFileSync(ui+'app.js','utf8').replace(/}\)\(\);\s*$/, String.raw`
 window.fixture = async () => {
   const log = window.log = [];
   cur='thispc';S.master = false; A.click1 = false; clearTimeout(statusT); conn = 'usb'; lockPanels();
   const entries = path => Array.from({length:80}, (_,i)=>({path:path+'/'+i+'.png',name:i+'.png',dir:false,size:90-i}));
   const originalViewer=openViewer;
   openPcViewer = (_,it)=>log.push(it.path);
   openViewer = (_,file)=>log.push(file.entry.path);
   confirmDlg = async title=>{log.push(title);return false};
   const pending = {};
   api = path=> path.includes('/list?') ? new Promise((resolve,reject)=>{
      pending[decodeURIComponent(path.split('path=')[1])] = {resolve,reject};
   }) : Promise.resolve({});
   const fill = (p,path) => { p.path=path;p.items=entries(path);setView(p,true,true);renderBody(p,p.items);setCrumbs(p,path); };
   const [a,b] = P; fill(a,'A'); fill(b,'B');
   const click = p=>p.body.querySelector('.row').click();
   const key = (key,ctrlKey=false)=> document.body.dispatchEvent(new KeyboardEvent('keydown',{key,bubbles:true,ctrlKey}));
   setMode('tabs',true); switchTab(0,true);click(a);switchTab(1,true);
   key('Delete');key('F2');key('Enter');
   const hidden = log.splice(0), renaming=!!a.body.querySelector('.ren');
   click(b);setSort(b,'size');setSort(b,'size');const selection=selItems(b).map(x=>x.path),anchor=b.anchor;
   const first=nav(b,'old',1,true), second=nav(b,'new',1,true);
   pending.new.resolve({path:'new',items:entries('new')});await second;
   pending.old.reject(Error('late'));await first;
   const path=b.path, visible=b.view[0].path;
   const slow=nav(b,'late',1,true), fresh=nav(b,'chosen',1,true);
   pending.chosen.resolve({path:'chosen',items:entries('chosen')});await fresh;
   pending.late.resolve({path:'late',items:entries('late')});await slow;
   if(b.path!=="chosen" || !b.view[0].path.startsWith("chosen/"))throw Error("late listing replaced the active folder");
   const c=newPane('list','C');fill(c,'C');renderTabs();switchTab(2,true);click(c);closeTab(2);
   await sleep(310);key('Delete');key('Enter');const closed=log.splice(0);
   fill(b,'B');FI.root='phone';FI.ready=true;FI.scope='scope';FI.items=entries('phone');fiRender(FI.items);
   window.useList = (files,compact,rm,two)=>{
     setMode(two?"two":"tabs",true);
     cur=files?'files':'thispc';
     Object.entries(pages).forEach(([k,p])=>{p.style.display=k===cur?'flex':'none';p.style.opacity='1';p.style.visibility='visible'});
     H.classList.toggle('compact',compact);H.classList.toggle('rm',rm);layoutPanes(false);
     window.list=files?fiList:b.body;
     window.list.scrollTop=150;
     window.log.length=0;
   };
   window.checkBehavior=async()=>{
     const requests=[], alerts=[];
     toast=(_,msg)=>alerts.push(msg);
     api=async(path,opts)=>{
       requests.push([path,opts?.json]);
       if(path.includes("save-from-iphone")) throw new ApiError(409, "Another Save to PC job is active.");
       if(path.includes("iphone-document"))return {blob:async()=>new Blob(["<b>read only</b>"])};
       if(path.includes("pc/transfer"))return {id:"copied"};
       if(path.includes("photos/items"))return {items:[{id:"two",name:"two.png"}],has_more:false};
       return {};
     };
     cur="thispc"; setMode("tabs",true);switchTab(0,true); click(a); key("c",true); switchTab(1,true); key("v",true);
     const transfer=requests.find(x=>x[0].includes("pc/transfer"))?.[1];
     fiSearch.dispatchEvent(new KeyboardEvent("keydown",{key:"v",ctrlKey:true,bubbles:true}));
     const copies=requests.filter(x=>x[0].includes("pc/transfer")).length;
     openViewer=originalViewer;cur="files";ST={browse_id:"one"};
     FI.ready=true;FI.scope="scope";FI.root="R";FI.items=FI.view=["b.png","x.bin","a.png","notes.txt"].map(name=>({name,path:"/"+name,scope:"scope",version:"rev",size:20}));
     fiOpen(FI.view[1]); const implicit=requests.some(x=>x[0].includes("save-from-iphone"));
     const until = async predicate=>{
       const deadline=performance.now()+3000;
       while(!predicate() && performance.now()<deadline) await new Promise(requestAnimationFrame);
     };
     fiOpen(FI.view[3]);await until(()=>vBody.querySelector('pre'));
     const documentText=vBody.textContent;
     fiOpen(FI.view[0]);key("ArrowRight");const next=vName.textContent;
     key("ArrowRight");const last=vName.textContent;
     key("ArrowLeft");const first=vName.textContent;
     fiSearch.dispatchEvent(new KeyboardEvent("keydown",{key:"ArrowRight",bubbles:true}));
     if(vName.textContent!==first)throw Error("arrow escaped the text field");
     cur="photos"; PH.more=true;PH.items=[{id:"one",name:"one.png"}];PH.offset=1;
     openViewer(PH.items[0]);key("ArrowRight");await until(()=>vName.textContent==="two.png");
     const boundary=vName.textContent;
     const baseApi=api;
     let deliver;
     api=(path,opts)=>path.includes("photos/items") ? new Promise(resolve=>{deliver=resolve}) : baseApi(path,opts);
     PH.more=true;key("ArrowRight");key("ArrowLeft");
     deliver({items:[{id:"three",name:"three.png"}],has_more:false});await PH.page;
     if(vName.textContent!=="one.png")throw Error("late page changed direction");
     key("Escape");if(viewerContext)throw Error("escape left the viewer active");
     openViewer(PH.items[1]);ST={browse_id:"different"};
     $("#vSave").click();
     api=baseApi;
     openViewer(PH.items[0]);
     const stale=$("#vSave").onclick;PH.loading=true;resetPhone();stale();const leaked=requests.some(x=>x[0].includes("save-from-iphone"));
     // The badge stays connected through wake. Only reads can resume.
     cur="files";conn="usb";PH.loading=true;resumeRead=true;
     ST={browse_id:"same",pin_set:true,usb_state:"connected",link:"usb"};
     UIS.files={root:"R",path:"/kept"};
     const reads=[];
     api=async(path,opts)=>{
       if(path==="/_nx_ui/status")return {...ST};
       if(path.includes("/roots"))return {roots:[{id:"R",title:"Root"}]};
       if(path.includes("files/list")){reads.push(decodeURIComponent(path));return {entries:[],scope:"fresh"}}
       return baseApi(path,opts);
     };
     await pollStatus();await until(()=>FI.ready);
     if(PH.loading || !FI.ready || FI.path!=="/kept" || FI.scope!=="fresh" || reads.length!==1)throw Error("connected wake failed");
     if(requests.some(x=>x[0].includes("save-from-iphone")))throw Error("wake replayed a write");
     api=baseApi;
     await saveToPc([{name:"a"}],"file");
     const row=(id,state)=>({id,key:"j"+id,src:"job",name:"a",label:"a",kind:"send",state,bytes:1,total:2,count:1,index:1});
     ingest([row("1","running"),row("2","running")]);
     const polls=[];
     api=(path,opts)=>path==="/_nx_ui/jobs" ? new Promise(resolve=>polls.push(resolve)) : baseApi(path,opts);
     const early=pollTransfers(), late=pollTransfers();
     polls[1]({jobs:[row("1","done")]});await late;
     polls[0]({jobs:[row("1","running"),row("2","done")]});await early;
     if(TRM.get("j2").t.state!=="running")throw Error("old poll won or missing item was finished");
     ingest([],new Set(["job"]));
     if(TRM.get("j2").t.state!=="unknown")throw Error("absent job lost");
     api=baseApi; ingest([row("2","failed")]);ingest([row("1","running")]);
     const outcome=TRM.get("j1").t.state, summary=trCount.textContent;
     return {transfer,copies,implicit,documentText,next,last,first,boundary,leaked,loading:PH.loading,busy:alerts.some(m=>/active/.test(m)),outcome,summary,speed:fmtSpeed(1000000)};
   };
   return {hidden,renaming,selection,anchor,path,visible,closed};
 };
})();`);
 await page.route('**/*',route=>{
   const f=new URL(route.request().url()).pathname.slice(1);
   if(f==='app.js')return route.fulfill({body:script,contentType:'text/javascript'});
   if(['index.html','app.css','Inter.woff2','logo.png'].includes(f))return route.fulfill({path:ui+f});
   if(f.endsWith('pc/roots'))return route.fulfill({json:{places:[],drives:[]}});
   return route.fulfill({json:{}});
 });
 await page.goto('http://fixture.local/index.html');
 await page.waitForFunction(()=>window.fixture && document.querySelectorAll('.pane .pin').length>=2);
 await page.evaluate(()=>document.fonts.ready.then(()=>true));
 const result=await page.evaluate(()=>fixture());console.log(result);
 assert.deepEqual(result,{hidden:[],renaming:false,selection:['B/0.png'],anchor:undefined,path:'new',visible:'new/79.png',closed:[]});
 async function verifyBehavior(){
   const results=await page.evaluate(()=>checkBehavior());console.log(results);
   assert.deepEqual(results,{transfer:{op:"copy",sources:["A/0.png"],dest:"B"},copies:1,implicit:false,documentText:"<b>read only</b>",next:"a.png",last:"a.png",first:"b.png",boundary:"two.png",leaked:false,loading:false,busy:true,outcome:"done",summary:"1 of 2 completed",speed:"1.00 MB/s"});
 }
 let cases=0;
 if(!process.env.NX_QUICK) for(const [width,height] of [[1260,800],[1280,800],[1310,800],[1440,740],[1440,800]]){
  await page.setViewportSize({width,height});
  for(const [files,two] of [[true,false],[false,false],[false,true]])for(const compact of [true,false])for(const rm of [true,false]){
   await page.emulateMedia({colorScheme:compact?'dark':'light',reducedMotion:rm?'reduce':'no-preference'});
   await page.evaluate(args=>useList(...args),[files,compact,rm,two]);
   await page.waitForTimeout(850);
   const {x,y,target}=await page.evaluate(()=>{
    const b=list.getBoundingClientRect();
    const row=[...list.querySelectorAll('.row')].filter(r=>r.getBoundingClientRect().bottom<b.bottom-3).at(-1);
    const r=row.getBoundingClientRect();window.testRow=row;
    return {x:r.x+50,y:r.bottom-2,target:+row.dataset.i};
   });
   await page.mouse.move(x,y);
   const samples=await page.evaluate(async()=>{
     const out=new Set();
     for(let i=0;i<60;i++){
       await new Promise(requestAnimationFrame);
       out.add([list.clientHeight,list.scrollTop,testRow.getBoundingClientRect().y].join(','));
       if(i===20)testRow.click();
     }
     return [...out];
   });
   await page.mouse.dblclick(x,y);
   assert.equal(samples.length,1,JSON.stringify({width,height,files,two,compact,rm,samples}));
   assert.deepEqual(await page.evaluate(()=>log),[(files?'phone':'B')+'/'+target+'.png']);
   cases++;
  }
 }
 await verifyBehavior();assert.deepEqual(errors,[]);console.log('Stable hover and double-click cases',cases);
 } finally {await browser.close()}
})().catch(e=>{console.error(e);process.exitCode=1});
