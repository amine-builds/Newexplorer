// CG-78-01..03. Execute both shipped dashboards in Edge. All network I/O is intercepted.
const fs = require('node:fs');
const assert = require('node:assert/strict');
const { chromium } = require('playwright');

(async () => {
  const browser = await chromium.launch({ channel: process.env.NX_BROWSER || 'msedge', headless: true });
  const failures = [];
  const ui = 'Companion/ui/';
  const script = fs.readFileSync(ui+'app.js','utf8').replace(/}\)\(\);\s*$/, `
    window.check = {
      started: () => started, stop: () => {clearTimeout(statusT); clearTimeout(pollT)},
      go, pollStatus, fiLoad, renderDrives, FI, PH, phAlbum, chip, phoneOk,
      retry: () => listingRetry
    };
  })();`);
  const html = fs.readFileSync('Companion/src/web_ui.html','utf8').replace(/\r\n/g,'\n')
    .replace('pollStatus();\nsetInterval(pollStatus, 2000);','')
    .replace('setInterval(pollTransfer, 500);','');

  async function run(label, link, scenario) {
    const page = await browser.newPage({viewport:{width:860,height:700},
      colorScheme:link==='wifi'?'light':'dark',reducedMotion:'reduce'});
    const errors = [];
    page.on('pageerror', e => errors.push(e.message));
    const status = {usb_state:'connected', link, pin_set:true, browse_id:'authorized',
      browse_reachable:true, device_serial:'one', shared_root:'shared'};
    const roots = [{id:'R',title:'Shared'},{id:'photos',title:'Photos',is_photos:true}];
    await page.route('**/*', r => {
      const f = new URL(r.request().url()).pathname.slice(1);
      if (f==='app.js') return r.fulfill({body:script,contentType:'text/javascript'});
      if (['index.html','app.css','Inter.woff2','logo.png'].includes(f)) return r.fulfill({path:ui+f});
      if (f==='_nx_ui/status') return r.fulfill({json:status});
      if (f.endsWith('pc/roots')) return r.fulfill({json:{places:[],drives:[]}});
      if (f.endsWith('/roots')) return r.fulfill({json:{roots}});
      return r.fulfill({json:{}});
    });
    try {
      if (scenario.startsWith('fallback-')) {
        // Keep the real same-origin sessionStorage and count reloads without navigating.
        await page.route('**/gate',r=>r.fulfill({contentType:'text/html',
          body:html.replace('location.reload();','window.reloads++;')}));
        await page.goto('http://fixture.local/gate');
        const result=await page.evaluate(async ({status,roots,scenario})=>{
          let reads=0, denied=0, writes=0; window.reloads=0;
          if(scenario==='fallback-empty')status.browse_id='';
          window.fetch=async(p,o={})=>{
            if((o.method||'GET')!=='GET')writes++;
            if(p==='/_nx_ui/status')return Response.json(status);
            reads++;
            if(scenario==='fallback-expired')
              return new Response('',{status:403,headers:{'X-NX-UI-Session':'expired'}});
            if(scenario==='fallback-empty')return new Response('',{status:401});
            if(p.includes('/photos/')){denied++;return new Response('',{status:403})}
            return Response.json({roots,entries:[]});
          };
          const now=Date.now();let tick=0;Date.now=()=>now+tick;
          for(let i=0;i<8;i++){tick+=20000;await pollStatus()}
          if(scenario==='fallback-photos')await apiIphone('/_nx_usb/photos/albums');
          if(scenario==='fallback-status'){
            window.fetch=async()=>new Response('',{status:409});
            const r=await listing('/_nx_usb/roots');
            return {code:r?.status,writes};
          }
          return {reads,denied,writes,reloads:window.reloads,open:state.unlocked};
        },{status,roots,scenario});
        assert.equal(result.writes,0);
        if(scenario==='fallback-expired')assert.ok(result.reloads===1&&!result.open,'expired cookie did not reload exactly once');
        if(scenario==='fallback-photos')assert.ok(!result.reloads&&result.open&&result.denied===2,'Photos denial reloaded or locked Files');
        if(scenario==='fallback-empty')assert.ok(!result.reloads&&!result.open&&result.reads<=1,'empty binding denial loop');
        if(scenario==='fallback-status')assert.equal(result.code,409,'missing HTTP status');
      } else if (scenario==='fallback') {
        await page.setContent(html);
        const result = await page.evaluate(async ({status, roots}) => {
          window.fetch = async (p,o={}) => {
            if ((o.method||'GET')!=='GET') throw Error('unexpected write');
            if (p==='/_nx_ui/status') return Response.json(status);
            return Response.json({roots,albums:[],items:[],entries:[]});
          };
          status.pin_set=false; status.browse_id='';
          await pollStatus();
          const gate = $('gateMessage').textContent+' '+$('gateRetryBtn').textContent;
          $('pinInput').focus();
          const visible = !$('pinForm').classList.contains('hidden') && document.activeElement===$('pinInput');
          const bounds=$('gateMessage').getBoundingClientRect();
          const fits=bounds.width>0 && bounds.left>=0 && bounds.right<=innerWidth;
          status.pin_set=true; status.browse_id='approved';
          await pollStatus();
          const icon=$('usbStatusIcon');
          return {gate,visible,fits,kind:icon.dataset.kind,
                  svg:!!icon.querySelector('svg path') && icon.getAttribute('aria-hidden')==='true',
                  text:$('usbStatusText').textContent,unlocked:state.unlocked};
        },{status,roots});
        const wifi=link==='wifi';
        assert.ok(result.visible && result.fits && result.unlocked && result.svg);
        const pinOK=wifi ? /Wi-Fi/.test(result.gate) && !/USB|cable/i.test(result.gate) : /USB/.test(result.gate);
        const iconOK=result.kind===link && result.text.includes(wifi?'Wi-Fi':'USB');
        assert.ok(pinOK && iconOK,'correct PIN copy='+pinOK+', correct connected icon='+iconOK);
      } else {
        await page.goto('http://fixture.local/index.html');
        await page.waitForFunction(()=>window.check?.started(),null,{timeout:5000});
        await page.evaluate(async ({status,roots,scenario})=>{
          const {stop,go,pollStatus,FI,PH,fiLoad,phAlbum,chip,phoneOk,retry}=window.check;
          stop();
          const expect=(ok,msg)=>{if(!ok)throw Error(msg)};
          const pause=ms=>new Promise(r=>setTimeout(r,ms));
          const until=async(test,msg)=>{
            for(let i=0;i<150;i++){if(test())return;await pause(20)}
            throw Error(msg);
          };
          let st={...status}, failList=false, failRoots=0, scope='folder', probes=0;
          let paths=[], albums=[], wrong=0, writes=0, release;
          const now=Date.now; let clock=now(); Date.now=()=>clock;
          window.fetch=async (p,o={})=>{
            if(p==='/_nx_ui/status')return Response.json(st);
            if(!p.startsWith('/api/iphone/')) {
              if((o.method||'GET')!=='GET' && p!=='/_nx_ui/ui-settings')writes++;
              return Response.json({});
            }
            if((o.method||'GET')!=='GET'||o.body)writes++;
            if(!st.browse_id||o.headers?.['X-NX-Browse']!==st.browse_id)wrong++;
            const query=new URL(p,location.href).searchParams;
            if(p.endsWith('/roots')){
              probes++;
              if(failRoots)return new Response('',{status:failRoots});
              return Response.json({roots});
            }
            if(p.endsWith('/albums')){
              const choices=[{id:'all',title:'All'}];
              if(!st.removed)choices.push({id:'favorite',title:'Chosen'});
              return Response.json({albums:choices});
            }
            if(p.includes('/files/list')||p.includes('/photos/items')){
              if(p.includes('/files/list'))paths.push(query.get('path'));
              else albums.push(query.get('album'));
              if(scenario==='leave-pending' && paths.length===2)await new Promise(r=>{release=r});
              if(failList)return new Response('',{status:scenario==='stale'?409:503});
              return Response.json({entries:[{name:'dir',path:'/dir',is_dir:true}],scope,items:[],has_more:false});
            }
            throw Error('unexpected phone route');
          };
          expect(phoneOk(),'initial credential not verified');
          if(scenario==='stale'){
            go('files',true);await until(()=>FI.ready,'initial folder');
            failList=true;await fiLoad('/nested');
            expect(!phoneOk()&&chip.dataset.icon==='warn','old epoch still shown as connected');
            failList=false;st.browse_id='new-epoch';probes=0;paths=[];
            await pollStatus();await until(()=>phoneOk()&&FI.ready,'new epoch was not verified');
            expect(probes>0&&paths.length===1&&paths[0]==='/','old epoch reused');
          } else if(scenario==='keys'||scenario==='switch'||scenario==='leave-denied'){
            go('files',true);await until(()=>FI.ready,'initial folder');
            await fiLoad('/nested',1,true);failList=true;await fiLoad('/nested');
            await pollStatus();await until(()=>retry()?.attempt===2,'no backoff');
            const count=paths.length, pending=retry(), history=FI.hist.length;
            if(scenario==='keys'){
              const keys=async()=>{
                let suppressed=true;
                for(const key of ['F5','Backspace','F5']){
                  const e=new KeyboardEvent('keydown',{key,bubbles:true,cancelable:true});
                  document.body.dispatchEvent(e);suppressed=suppressed&&e.defaultPrevented;
                }
                await fiLoad('/nested');await pause(180);
                expect(suppressed&&paths.length===count&&FI.hist.length===history,'locked shortcut bypassed readiness');
              };
              await keys();expect(retry()===pending,'shortcut reset backoff');
              go('home',true);go('files',true);await keys();
              failList=false;await pollStatus();await until(()=>FI.ready,'after keyboard outage');
              const e=new KeyboardEvent('keydown',{key:'F5',bubbles:true,cancelable:true});
              document.body.dispatchEvent(e);
              await until(()=>paths.length===count+2&&FI.ready,'healthy F5 disabled');
            } else {
              go('photos',true);expect(!phoneOk()&&!retry()&&!albums.length,'switch bypassed verification');
              failList=false;probes=0;failRoots=scenario==='leave-denied'?401:0;
              await pollStatus();
              if(failRoots){
                for(let i=0;i<6;i++){clock+=20000;await pollStatus()}
                expect(!phoneOk()&&probes===1&&!albums.length,'denied discovery loop');
              }else{
                await until(()=>albums.length&&!PH.loading,'switch to photos');
                failList=true;phAlbum.dispatchEvent(new Event('change'));
                await until(()=>retry(),'photos outage');
                go('files',true);failList=false;await pollStatus();
                await until(()=>FI.ready&&phoneOk(),'switch back to files');
              }
            }
          } else if(scenario.startsWith('leave-')){
            const view=scenario==='leave-pending'?'files':scenario.slice(6);
            failList=true;go(view,true);
            await until(()=>retry(),'missing outage');
            await pollStatus();
            if(scenario==='leave-pending')await until(()=>release,'retry not started');
            else await until(()=>retry()?.attempt===2,'missing second failure');
            const reads=paths.length+albums.length;
            failRoots=503; probes=0;go('home',true);
            if(release){failList=false;release();await pause(240)}
            window.check.renderDrives();
            const drive=document.querySelector('#drives .drive.iphone .meta');
            expect(!phoneOk() && !retry() && chip.dataset.icon==='warn' && drive?.textContent.includes('Reconnecting'),
                   'navigation falsely restored Connected');
            await pollStatus();await pollStatus();
            expect(probes===1 && !phoneOk() && chip.dataset.icon==='warn','cached reachability bypassed failed verification');
            expect(paths.length+albums.length===reads,'replayed a hidden listing');
            failRoots=0; clock+=13000; await pollStatus();
            expect(probes===2 && phoneOk() && chip.dataset.icon===status.link,'authenticated verification did not recover');
          } else {
            go('files',true); await until(()=>FI.ready,'initial folder');
            await fiLoad('/kept'); expect(FI.path==='/kept','nested folder');
            go('photos',true);await until(()=>albums.length && !PH.loading,'initial album');
            phAlbum.value='favorite';phAlbum.dispatchEvent(new Event('change'));
            await until(()=>albums.includes('favorite')&&!PH.loading,'album selection');
            const photosFirst=scenario==='same-photos';
            if(!photosFirst)go('files',true);
            paths=[];albums=[];
            const usb=status.link==='usb';
            const gap={...status,browse_id:'',pin_set:false,browse_reachable:false,
              device_serial:usb?status.device_serial:null,usb_state:usb?'waiting_for_app':'waiting_for_iphone'};
            st=gap;
            await pollStatus();await pollStatus();
            expect(!phoneOk()&&!FI.ready&&!PH.items.length&&!retry(),'data retained during gap');
            st={...status};
            if(scenario==='device')st.device_serial='other';
            if(scenario==='grant'||scenario==='epoch')st.browse_id=scenario;
            if(scenario==='share')st.shared_root='other';
            if(scenario==='root')roots[0].id='another';
            if(scenario==='scope')scope='replacement';
            if(scenario==='denied')failRoots=401;
            if(scenario==='removed-album')st.removed=true;
            if(scenario==='same'||photosFirst)failRoots=503;
            await pollStatus();
            if(scenario==='denied'||scenario==='same'||photosFirst){
              expect(!phoneOk()&&!paths.length&&!albums.length,'restored before verification');
              if(photosFirst){st=gap;await pollStatus();st={...status}}
              failRoots=0;clock+=13000;await pollStatus();
            }
            if(scenario==='denied'){
              expect(!phoneOk()&&!paths.length&&!albums.length,'rejected grant restored');
            } else {
              if(photosFirst){
                await until(()=>albums.length&&!PH.loading,'no fresh albums');
                expect(!paths.length,'hidden Files read');go('files',true);
              }
              await until(()=>FI.ready,'no fresh listing');
              const folder=FI.path;
              if(!photosFirst){go('photos',true);await until(()=>albums.length&&!PH.loading,'no fresh albums')}
              if(scenario==='removed-album'){
                expect(albums[0]==='all' && !albums.includes('favorite'),'reused unavailable album');
              }else if(scenario==='same'||photosFirst){
                expect(folder==='/kept'&&albums[0]==='favorite','identical session lost folder or album');
              }else if(scenario==='scope'){
                expect(folder==='/'&&!FI.items.some(it=>it.scope==='folder'),'replaced folder was restored');
              }else{
                expect(folder==='/'&&!paths.includes('/kept'),'other session inherited a path');
                if(scenario!=='root')expect(!albums.includes('favorite'),'other session inherited album');
              }
            }
          }
          expect(!writes&&!wrong,'write or unbound phone read');
        },{status,roots,scenario});
      }
      assert.deepEqual(errors,[]);
      console.log('PASS',label,link,scenario);
    } catch(e) {
      failures.push(label+' '+link+' '+scenario);
      console.error('FAIL',label,link,scenario,e.message.split('\n')[0]);
    } finally {await page.close()}
  }
  try {
    for(const link of ['wifi','usb']){
      await run('IR-78-07',link,'stale');
      for(const test of ['keys','switch','leave-denied'])await run(test==='keys'?'IR-78-03':'IR-78-T4',link,test);
      for(const view of ['photos','files'])await run('CG-78-01',link,'leave-'+view);
      await run('CG-78-01',link,'leave-pending');
      for(const test of ['same','same-photos','removed-album','device','grant','epoch','share','root','scope','denied'])await run('CG-78-02',link,test);
      await run('CG-78-03',link,'fallback');
    }
    for(const test of ['empty','expired','photos','status'])await run('IR-78-06','wifi','fallback-'+test);
    assert.equal(failures.length,0,failures.join(', '));
  } finally {await browser.close()}
})().catch(e=>{console.error(e.message);process.exitCode=1});
