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
    window.checkRecovery=async()=>{
     if(document.hidden||!document.hasFocus())throw Error("fixture needs a visible document");
     clearTimeout(uisT);clearTimeout(statusT);clearTimeout(pollT);
     const counts=[],writes=[];
     persist=()=>{};
     const polls=async()=>{for(let i=0;i<10;i++)await pollStatus();};
     const settle=async()=>{await sleep(200);if(PH.loading)await PH.page;};
     const setup=(link,page)=>{
       deniedBrowse=null;conn=link;cur=page;resetPhone();
       // Each synthetic session starts after successful verification.
       needsReadiness=false;pausedNavigation=null;lockPanels();
       Object.entries(pages).forEach(([k,p])=>{p.style.display=k===cur?'flex':'none';p.style.visibility='visible';p.style.opacity='1'});
       ST={browse_id:'stable',device_serial:'demo',shared_root:'safe',pin_set:true,usb_state:'connected',link};
       FI.root='R';FI.roots=[{id:'R'}];FI.path='/';FI.scope='scope';
       PH.offset=0;PH.albums=[{id:'all'}];PH.more=false;
     };
     let listings,failures,code,scope,seen;
     function respond(n=1,error=503,returned='scope'){
       listings=[];failures=n;code=error;scope=returned;seen=0;
       api=async(path,opts={})=>{
         if((opts.method||'GET')!=='GET'||opts.body||opts.json)writes.push(path);
         if(path==='/_nx_ui/status'){seen++;return {...ST}}
         if(path.includes('/photos/items')||path.includes('/files/list')){
           listings.push(decodeURIComponent(path));
           if(failures-->0)throw new ApiError(code,'sleep');
           if(path.includes('/photos/items'))return {items:[{id:'loaded',name:'new.png'}],has_more:false};
           return {scope,entries:[{path:'/demo',name:'demo'}]};
         }
         if(path.endsWith('/roots'))return {roots:[{id:'R'}]};
         return {};
       };
     }
     for(const link of ['usb','wifi']) for(const view of ['first','later','root','nested']){
       const photos=view==='first'||view==='later', later=view==='later', path=view==='nested'?'/kept':'/';
       setup(link,photos?'photos':'files');respond();
       if(later){PH.items=[{id:'kept',name:'old.png'}];PH.offset=1;PH.more=true}
       FI.path=path;
       if(photos)await loadPhotos(!later);else await fiLoad(path,1,false);
       await polls();await settle();
       const ok=photos?PH.items.map(i=>i.id).join(',')===(later?'kept,loaded':'loaded') && PH.offset===PH.items.length:
         FI.ready&&FI.path===path&&FI.scope==='scope'&&FI.items.length===1;
       if(seen!==10||!ok||listings.length!==2||listings[0]!==listings[1])counts.push([link,view,listings.length,ok]);
     }
     if(counts.length)throw Error('visible recovery failed '+JSON.stringify(counts));
     for(const page of ['files','photos']){
       const load=()=>page==='photos'?loadPhotos(true):fiLoad('/kept',1,false);
       setup('usb',page);respond(2);await load();await polls();await settle();await polls();
       const button=pages[page].querySelector('[data-list-retry]');
       if(listings.length!==2||!button?.getClientRects().length||button.hidden)throw Error('unbounded or missing Retry '+page);
       button.click();await settle();await polls();
       if(listings.length!==3||button.getClientRects().length||(page==='files'?!FI.ready:PH.items.length!==1))throw Error('manual retry '+page);
       setup('usb',page);respond(1,403);await load();await polls();await settle();
       if(listings.length!==1||button.getClientRects().length)throw Error('retried denial '+page);
       setup('usb',page);respond();await load();go('home',true);await polls();await settle();
       if(listings.length!==1)throw Error('read after navigation');
     }
     setup('wifi','files');respond(1,503,'changed');FI.path='/kept';await fiLoad('/kept',0,false);await polls();await settle();
     if(FI.ready||FI.scope||listings.length!==2)throw Error('changed scope accepted');
     setup('wifi','files');respond();await fiLoad('/kept',1,false);fiRoot.innerHTML='<option value="other">Other</option>';
     fiRoot.dispatchEvent(new Event('change'));await polls();await settle();
     if(listings.length!==2||!listings[1].includes('root=other')||FI.path!=='/')throw Error('old root reused');
     // Both roots use "/" but a fresh navigation must not inherit the old scope.
     setup('wifi','files');respond(1,503,'other-scope');fiRoot.dispatchEvent(new Event('change'));
     await settle();await polls();await settle();
     if(listings.length!==2||!FI.ready||FI.scope!=='other-scope'||FI.root!=='other')throw Error('cross-root scope');
     setup('wifi','files');respond();await fiLoad('/kept',1,false);const prev=api;
     api=(path,opts)=>path==='/_nx_ui/status'?Promise.resolve({...ST,browse_id:'new'}):prev(path,opts);
     await polls();await settle();if(listings.slice(1).some(p=>p.includes('kept')))throw Error('old grant reused');
     for(const page of ['files','photos']){
       setup('usb',page);respond(0);FI.roots=[];PH.albums=[];
       const ok=api;let calls=0;
       api=(path,opts)=>{
         if((path.endsWith('/albums')||path.endsWith('/roots'))&&++calls===1)throw new ApiError(503,'asleep');
         return ok(path,opts);
       };
       if(page==='files')await startFiles();else await startPhotos();
       await polls();await settle();
       if(calls!==2||listings.length!==1)throw Error('initial discovery '+page);
     }
     setup('usb','files');respond(1,401);const staleStatus={...ST},denied=api;
     api=(path,opts)=>path==='/_nx_ui/status'?Promise.resolve({...staleStatus}):denied(path,opts);
     await fiLoad('/kept');await polls();await settle();
     if(listings.length!==1||phoneOk()||FI.ready)throw Error('401 was retried');
     // Build 78. Advance only the backoff clock. Production fetch handlers,
     // control state, poll decisions and navigation run in the real page.
     const realNow=Date.now;
     let now=realNow(), cycles=0;
     Date.now=()=>now;
     try {
       for(const link of ['wifi','usb'])for(const page of ['files','photos']){
         const read=()=>page==='files'?fiLoad('/kept'):loadPhotos(true);
         for(let cycle=0;cycle<3;cycle++){
           setup(link,page);respond(7,[502,504,0][cycle]);ST.browse_reachable=true;
           await read();
           for(let attempt=1;attempt<=7;attempt++){
             if(!listingRetry||phoneOk()||chip.dataset.icon!=='warn')throw Error('false connected '+link+' '+page+' '+attempt+' '+conn+' '+chip.dataset.icon);
             if(listingRetry.due-now>12000||listingRetry.attempt!==attempt)throw Error('backoff limit');
             if(attempt>1){
               await polls();
               if(listings.length!==attempt)throw Error('storm while waiting');
             }
             now+=12001;
             await pollStatus();await settle();
           }
           if(listings.length!==8||new Set(listings).size!==1||listingRetry||!phoneOk()||
              chip.dataset.icon!==link||(page==='files'?FI.path!=='/kept':PH.items.length!==1))
             throw Error('prolonged listing outage '+link+' '+page);
           cycles++;
         }
         setup(link,page);respond(1);await read();
         const healthy=api;
         ST.browse_reachable=false;
         await polls();
         if(listings.length!==1||phoneOk()||chip.dataset.icon!=='warn')throw Error('presence bypassed failed probe');
         ST.browse_reachable=true;
         let resume;
         api=async(p,o)=>{
           if(p.includes('/photos/items')||p.includes('/files/list'))await new Promise(r=>{resume=r});
           return healthy(p,o);
         };
         await pollStatus();await polls();
         if(!listingRetry?.busy||phoneOk())throw Error('missing in-flight guard');
         const old=ST.browse_id;
         api=(p,o)=>p==='/_nx_ui/status'?Promise.resolve({...ST,browse_id:'',pin_set:false}):healthy(p,o);
         await pollStatus();resume();await settle();await polls();
         if(conn!=='lock'||FI.ready||PH.items.length||listingRetry||ST.browse_id===old)throw Error('revoked while retrying');
         // With a stale watcher, a rejected credential must not run in a loop.
         setup(link,page);respond(0);ST.browse_reachable=true;
         let probes=0;
         const active=api;
         api=async(p,o)=>{
           if(p.endsWith('/roots')){probes++;throw new ApiError(401,'denied')}
           if(p==='/_nx_ui/status')return {...ST,pin_set:true};
           return active(p,o);
         };
         setConn('warn');await polls();
         if(conn!=='lock'||probes!==1||listings.length)throw Error('repeated rejected credential');
         setup(link,page);respond(0);ST.browse_reachable=false;
         await polls();
         if(chip.dataset.icon!=='warn'||phoneOk()||listings.length)throw Error('cache was shown as connected');
         ST.browse_reachable=true;await polls();await settle();
         if(!phoneOk()||listings.length!==1||chip.dataset.icon!==link)throw Error('watcher recovery '+link+' '+page);
       }
     } finally {Date.now=realNow}
     if(writes.length)throw Error('replayed writes '+writes.length);
     return {stable:8,cycles,writes:writes.length,focused:document.hasFocus()};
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
     const doc=vBody.querySelector('pre.phoneDocument');
     doc.focus();
     const arrow=new KeyboardEvent("keydown",{key:"ArrowLeft",bubbles:true,cancelable:true});
     doc.dispatchEvent(arrow);
     const documentKept=!arrow.defaultPrevented && doc.isConnected && vName.textContent==="notes.txt";
     const fileApi=api;
     for(const [status,message] of [[404,"no longer"],[409,"Refresh"]]){
       api=(path,opts)=>path.includes("iphone-document")?Promise.reject(new ApiError(status,"guard")):fileApi(path,opts);
       fiOpen(FI.view[3]);await until(()=>vBody.textContent.includes(message));
       if(!vBody.textContent.includes(message))throw Error("document error "+status);
     }
     api=fileApi;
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
     cur="files";conn="usb";PH.loading=true;
     ST={browse_id:"same",pin_set:true,usb_state:"connected",link:"usb"};
     UIS.files={root:"R",path:"/kept"};
     const reads=[];
     api=async(path,opts)=>{
       if(path==="/_nx_ui/status")return {...ST};
       if(path.includes("/roots"))return {roots:[{id:"R",title:"Root"}]};
       if(path.includes("files/list")){reads.push(decodeURIComponent(path));return {entries:[],scope:"fresh"}}
       return baseApi(path,opts);
     };
      document.dispatchEvent(new Event("visibilitychange"));
      await until(()=>FI.ready);clearTimeout(statusT);clearTimeout(pollT);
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
     const waiting=trCount.textContent;
     api=baseApi; ingest([row("2","failed")]);ingest([row("1","running")]);
     const outcome=TRM.get("j1").t.state, summary=trCount.textContent;
     return {documentKept,waiting,transfer,copies,implicit,documentText,next,last,first,boundary,leaked,loading:PH.loading,busy:alerts.some(m=>/active/.test(m)),outcome,summary,speed:fmtSpeed(1000000)};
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
    console.log(await page.evaluate(()=>checkRecovery()));
   assert.deepEqual(results,{documentKept:true,waiting:"Waiting for status",transfer:{op:"copy",sources:["A/0.png"],dest:"B"},copies:1,implicit:false,documentText:"<b>read only</b>",next:"a.png",last:"a.png",first:"b.png",boundary:"two.png",leaked:false,loading:false,busy:true,outcome:"done",summary:"1 of 2 completed",speed:"1.00 MB/s"});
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

 // The port root is the fallback window. Use its real poll and GET paths.
 const fallback = await browser.newPage({viewport:{width:840,height:720},colorScheme:'dark'});
 fallback.on('pageerror', e => errors.push(e.message));
 const html=fs.readFileSync('Companion/src/web_ui.html','utf8').replace(/\r\n/g,'\n')
   .replace('pollStatus();\nsetInterval(pollStatus, 2000);','')
   .replace('setInterval(pollTransfer, 500);','');
 await fallback.route('**/*',r=>r.fulfill({status:204}));
 await fallback.setContent(html);
 const checked=await fallback.evaluate(async()=>{
   const status={usb_state:'connected',browse_id:'grant',pin_set:true,browse_reachable:false,link:'wifi'};
   const methods=[];let reads=0,failures=4,denied=false;
   window.fetch=async(path,opts={})=>{
     methods.push(opts.method||'GET');
     if(path==='/_nx_ui/status')return Response.json(status);
     if(path.startsWith('/api/iphone/')){
       reads++;
       if(opts.headers['X-NX-Browse']!==status.browse_id)throw Error('wrong binding');
       if(denied)return new Response('',{status:401});
       if(path.includes('/files/list')&&failures-->0)return new Response('',{status:502});
       return Response.json({roots:[{id:'R',name:'App'}],albums:[],items:[{id:'a',name:'image'}],
         entries:[{name:'folder',is_dir:true,path:'/folder'}]});
     }
     throw Error('unexpected route');
   };
   await pollStatus();
   if(reads||state.unlocked||!$('usbStatusText').textContent.includes('Reconnecting'))throw Error('cached fallback');
   status.browse_reachable=true;
   const clock=Date.now;let now=clock();Date.now=()=>now;
   for(let n=0;n<5;n++){now+=15000;await pollStatus()}
   if(!state.unlocked||state.photos.length!==1||state.files.length!==1||
      !$('usbStatusText').textContent.includes('Wi-Fi'))throw Error('fallback recovery');
   status.browse_id='other';denied=true;
   await pollStatus();const after=reads;
   for(let n=0;n<6;n++){now+=15000;await pollStatus()}
   if(reads!==after||state.unlocked||state.files.length||state.photos.length)throw Error('fallback denial');
   Date.now=clock;
   return methods.every(x=>x==='GET');
 });
 assert.equal(checked,true);assert.deepEqual(errors,[]);console.log('Fallback listing recovery passed');
 } finally {await browser.close()}
})().catch(e=>{console.error(e);process.exitCode=1});
