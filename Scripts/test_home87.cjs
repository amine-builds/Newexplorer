// Run from the repository root with node Scripts/test_home87.cjs.
// Build 87: Home in the window. Real window code, with devices, drives and folders that are made up.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const source = fs.readFileSync(process.argv[2] || 'Companion/ui/app.js', 'utf8').replace(/\r\n/g,'\n');
const html = fs.readFileSync(process.argv[3] || 'Companion/ui/index.html', 'utf8').replace(/\r\n/g,'\n');
function part(first, next) {
 const a=source.indexOf(first), b=source.indexOf(next,a+first.length);
 assert.ok(a>=0 && b>a,first); return source.slice(a,b);
}
const made={}, said=[], asked=[], gone=[]; let there=()=>true, saved=0, pane={id:'pane'}, answer=null;
const el=id=>made[id] ||= {id,hidden:true,disabled:false,innerHTML:'',textContent:'',dataset:{},on:{},addEventListener(k,f){ this.on[k]=f; },getBoundingClientRect:()=>({left:0,top:0}),querySelectorAll:()=>[]};
const nav=name=>({dataset:{nav:name},hidden:false}), navs=['home','devices','thispc','photos','files','settings'].map(nav);
const context=vm.createContext({console,JSON,Map,Date,Math,Promise,assert,
 $:(q,box)=>el((box?box.id+' ':'')+q), $$:(q,box)=>el((box?box.id+' ':'')+q).list||[], navs, cur:'home', conn:null, shown:null, DV:{devs:[]}, ROOTS:{drives:[]}, UIS:{}, CONN_ICON:{},
 homeMain:el('main'), devCard:el('#devCard'), devNote:el('#devNote'), devPic:el('#devPic'), drivesEl:el('#drives'), ws:el('ws'), document:{hidden:false,activeElement:null,createElement:()=>({setAttribute(){},on:{},addEventListener(k,f){ this.on[k]=f; }})},
 api:async(path,init)=>{ asked.push([path,init&&init.json]); if(answer) await answer; if(path.endsWith('/there')) return {there:init.json.paths.map(there)}; if(path.endsWith('/roots')) return context.ROOTS2; return {}; },
 persist:()=>{ saved++; }, toast:(k,t)=>said.push(t), renderDrives:()=>gone.push('drives'), fail:()=>said.push('red'), setTimeout:()=>0,
 go:n=>gone.push('go '+n), nav:(p,path)=>gone.push('open '+path), commandPane:()=>pane, txOpen:pid=>gone.push('text '+pid), pinEnd:()=>gone.push('pin-end'), settingsTab:t=>gone.push('tab '+t), dvOpen:pid=>gone.push('page '+pid),
 closeMenu(){}, placeMenu:(m,x,y)=>{ context.menu={m,x,y}; },
});
const run=code=>vm.runInContext(code,context);
run('function esc(s) { return String(s).replace(/[&<>"]/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", \'"\': "&quot;" }[c])); }');
run(part('const baseName = ','\n')); run(part('function parentOf(path) {','\n}')+'\n}'); run(/const sepOf = .*|function sepOf[^]*?\n}/.exec(source)[0]);
run(part('/* The drawings are ours','/* The list. */')); run(part('const DV_SVG = {','const dvLevel')); run(part('function fmtSize(n)','\n')); run(part('const MB = ','\n'));
run(part('function navShow() {','const firstShow')); run(part('let rootsNow = null','drivesEl.addEventListener("click"')); run(part('/* ================= HOME','setInterval('));
const call=(name,...args)=>{ context.args=args; return run(`${name}(...args)`); };
const words=h=>h.replace(/<svg[\s\S]*?<\/svg>/g,'').replace(/<[^>]+>/g,'|').replace(/\|+/g,'|');
const phone=(more={})=>({pairing_id:'p1',name:'My phone',system:'ios',title:'iPhone 17',shape:'island',state:'approved',connected:true,active:true,way:'usb',cable:true,wifi:true,allow:['clipboard'],last:{os:'27.2'},...more});
const old=(more={})=>phone({pairing_id:'p2',name:'Old phone',active:false,way:'wifi',cable:false,allow:[],...more});
const show=(state,...devs)=>{ context.conn=context.shown=state; context.DV.devs=devs; run('homeAgain()'); return { row:!made['#devCard'].hidden, name:made['#devName'].textContent, btns:made['#devBtns'].innerHTML, others:made['#homeOthers'].innerHTML, none:!made['#homeNone'].hidden, photos:!navs[3].hidden, files:!navs[4].hidden }; };
const click=(act,where)=>made.main.on.click({target:{closest:q=>q==='[data-act]'&&act?{dataset:{act}}:q==='.hmdev'&&where?.pid!==undefined?{dataset:{pid:where.pid}}:where?.[q]||null}});
(async()=>{
 // 1. From top to bottom as it was ordered, and the three switches stand in the Settings under Connections, not on Home.
 const home=html.slice(html.indexOf('data-pg="home"'),html.indexOf('data-pg="devices"')), places=['id="awHome"','id="devCard"','id="homeOthers"','id="homeNone"','id="homeDrives"','id="homePins"','>Transfers<'].map(x=>home.indexOf(x));
 assert.ok(places.every((x,i)=>x>0&&(!i||x>places[i-1])),String(places)); assert.ok(!/class="[^"]*tile/.test(home));
 const settings=html.slice(html.indexOf('id="paneConn"'),html.indexOf('id="paneAbout"'));
 for(const id of ['swLan','swAuto','swShared']) { assert.ok(settings.includes(`id="${id}"`)&&!home.includes(id),id); assert.ok(source.includes(`$("#${id}")`)); }
 for(const title of ['Photos','iPhone Files']) assert.ok(new RegExp(`<a class="nav" href="#" title="${title}" hidden>`).test(html),title);
 // 2. Before the engine has answered, nothing is said about devices. Then: no device, one quiet line, and no phone pages at the left.
 let h=show(null); assert.ok(!h.row&&!h.none&&!h.photos&&!h.files);
 h=show('off',phone({connected:false,active:false})); assert.ok(!h.row&&h.none&&!h.photos&&!h.files&&!h.others);
 context.cur='photos'; h=show('off'); assert.ok(h.photos&&!h.files,'the page that is open keeps its entry'); context.cur='home';
 // 3. The phone of this window: one row, Open files and Send text. The others have a row each, and say why their files don't open.
 h=show('usb',phone(),old()); assert.ok(h.row&&!h.none&&h.photos&&h.files); assert.equal(h.name,'My phone'); assert.match(words(h.btns),/Open files\|Send text/); assert.ok(!/disabled/.test(h.btns)&&!/Disconnect/.test(h.btns));
 assert.equal(made['#devNote'].textContent,'iPhone 17 · iOS 27.2'); assert.equal(h.others.split('hmdev').length,2); assert.match(words(h.others),/Old phone\|iPhone 17 · iOS 27.2\|Wi-Fi\|Open files\|Send text/);
 assert.ok(h.others.includes('one phone at a time')&&h.others.includes('Turn on Text in both directions')&&h.others.includes('data-pid="p2"'));
 // 4. With the PIN only: no page, so Disconnect stands in the row. Waiting for it: no buttons. With the key and a missing PIN a text can still go.
 h=show('wifi'); assert.equal(h.name,'iPhone'); assert.ok(made['#devOpen'].disabled&&/Open files\|Disconnect/.test(words(h.btns)));
 h=show('lock'); assert.ok(h.row&&h.photos&&!h.btns); h=show('warn'); assert.ok(h.row&&/disabled title="Reconnecting…"/.test(h.btns)&&!/Disconnect/.test(h.btns));
 h=show('lock',phone()); assert.ok(/disabled title="Enter the PIN first\."/.test(h.btns)&&/data-act="write"><svg/.test(h.btns));
 // 5. Only the shared folder is in use: one row, never two for the same phone.
 h=show('share'); assert.ok(h.row&&!h.none&&!h.btns); h=show('share',old()); assert.ok(!h.row&&!h.none&&h.others.includes("can't be opened here now")&&!h.others.includes('at a time'));
 // 6. Nothing that a phone says can become a part of the page.
 h=show('usb',phone(),old({pairing_id:'"><u>',name:'<img src=x>',title:'<i>'})); for(const bad of ['<img','<i>','"><u>']) assert.ok(!h.others.includes(bad),bad);
 // 7. The buttons go to the right device and the right page.
 for(const [act,pid,goes] of [['open','p1','go files'],['write','p2','text p2'],['page','p2','go devices,page p2'],['pin-end','','pin-end'],['page','','']]) { gone.length=0; click(act,{pid}); assert.equal(gone.join(),goes,act); }
 gone.length=0; click('',{'#homeAdd':{}}); assert.equal(gone.join(),'tab conn,go settings');
 // 8. Drives: asked for once at a time, drawn when something has changed.
 context.ROOTS2={drives:[{name:'Data (D:)',path:'D:\\',total:2048,free:1024},{name:'DVD (E:)',path:'E:\\',total:0,free:0}]}; gone.length=asked.length=0;
 const cards=['D:\\','E:\\'].map(p=>({dataset:{path:p},cloneNode:()=>({classList:{remove(){}},outerHTML:`<${p}>`}),meta:{}})); made['#drives .drive']={list:[...cards,{dataset:{}}]};
 const box=el('#homeDrives .drives'); box.id='box'; box.children=[{id:'c0'},{id:'c1'}]; await Promise.all([run('rootsLoad()'),run('rootsLoad()')]); assert.equal(asked.length,1);
 assert.equal(box.innerHTML,'<D:\\><E:\\>'); assert.ok(!made['#homeDrives'].hidden); assert.equal(made['c0 .meta'].textContent,'1 KB free of 2 KB'); assert.equal(made['c1 .meta'].textContent,'Not ready');
 await run('rootsLoad()'); assert.deepEqual([asked.length,gone.length],[2,1],'the same answer draws nothing'); click('',{'.drive':{dataset:{path:'D:\\'}}}); assert.deepEqual(gone.slice(1),['go thispc','open D:\\']);
 // 9. Pin and remove. The same folder never stands there twice, whatever its letters, and what isn't a path is left out.
 const pins=()=>[...context.UIS.pins], list=()=>made['#homePins .hmpins'].innerHTML; context.UIS={pins:[7,null,'','C:\\Old']};
 call('pinSet','D:\\Photos',true); call('pinSet','d:\\photos',true); assert.deepEqual(pins(),['C:\\Old','d:\\photos']); assert.equal(saved,2); assert.ok(call('pinned','D:\\PHOTOS')&&!call('pinned','D:\\'));
 assert.ok(!made['#homePins'].hidden&&/Old\|C:\\\|/.test(words(list()))); call('pinSet','D:\\Photos',false); assert.deepEqual(pins(),['C:\\Old']);
 // 10. One that is missing stands there in grey. A tap looks once more, then says so, and opens nothing. It opens when it's back.
 there=()=>false; gone.length=said.length=0; await run('pinsLook()'); assert.ok(/hmpin off/.test(list())&&words(list()).includes('Not there now · C:\\'));
 await call('homeOpen','C:\\Old',true); assert.deepEqual([said.join(),gone.length],["Old isn't there now",0]); there=()=>true; await call('homeOpen','C:\\Old',true); assert.deepEqual(gone,['go thispc','open C:\\Old']); assert.ok(!/hmpin off/.test(list()));
 // 11. Two looks at once are one question, and a pin that came meanwhile stays as it is.
 asked.length=0; let let_go; answer=new Promise(r=>let_go=r); const one=run('pinsLook()'), two=run('pinsLook()'); call('pinSet','D:\\New',true); answer=null; let_go(); await one; await two; assert.equal(asked.length,1); assert.deepEqual(pins(),['C:\\Old','D:\\New']); assert.ok(list().includes('D:\\New'));
 // 12. The menu of a pinned folder, and the one in This PC. No list of the last files.
 const pin={dataset:{path:'C:\\Old'},getBoundingClientRect:()=>({left:100,top:200})}; made['#homePins'].on.contextmenu({target:{closest:()=>pin},preventDefault(){},clientX:0,clientY:0}); assert.deepEqual([words(context.menu.m.innerHTML),context.menu.x,context.menu.y],['|Open|Remove from Home|',120,220]);
 context.menu.m.on.click({target:{closest:()=>({dataset:{a:'unpin'}})}}); assert.deepEqual(pins(),['D:\\New']);
 const menu=part('function paneMenu(','function rename('); assert.match(menu,/if \(one && one\.dir && real\) h \+= pinned\(one\.path\) \? MB\("unpin"/); assert.match(menu,/pinSet\(one\.path, a === "pin"\)/); assert.ok(!/recent/i.test(home));
 // 13. Home looks when it comes up, and only then.
 asked.length=0; context.cur='photos'; run('homeLook()'); context.cur='home'; context.document.hidden=true; run('homeLook()'); assert.equal(asked.length,0); context.document.hidden=false; run('homeLook()'); await null; assert.deepEqual(asked.map(a=>a[0]),['/_nx_ui/pc/roots','/_nx_ui/pc/there']); assert.match(source,/onShow\.home = \(\) => \{[^}]*homeLook\(\); \};/);
 // 14. Home came up with nothing pinned. What is pinned later is looked at all the same.
 await run('pinsLook()'); context.UIS.pins=[]; await run('pinsLook()'); context.UIS.pins=['D:\\Later']; there=()=>false; asked.length=0; await run('pinsLook()'); assert.equal(asked.length,1); assert.ok(/hmpin off/.test(list()),list());
 console.log('Home in the window: 14 of 14.');
})().catch(e=>{ console.error(e); process.exit(1); });
