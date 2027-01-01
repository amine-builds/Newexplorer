// Run from the repository root with node Scripts/test_name_question87.cjs.
// Build 87: the question "Name already exists" in the window. Real window code, with a copy that is made up.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const source = fs.readFileSync(process.argv[2] || 'Companion/ui/app.js', 'utf8').replace(/\r\n/g,'\n');
const html = fs.readFileSync(process.argv[3] || 'Companion/ui/index.html', 'utf8').replace(/\r\n/g,'\n');
function part(first, next) {
 const a=source.indexOf(first), b=source.indexOf(next,a+first.length);
 assert.ok(a>=0 && b>a,first); return source.slice(a,b);
}
const box=html.slice(html.indexOf('id="ask"'),html.indexOf('id="viewer"')), made={}, asked=[], said=[]; let fails=false;
const el=id=>made[id] ||= {id,hidden:true,checked:true,textContent:'',innerHTML:'',dataset:{},on:{},classList:{add(){},remove(){}},addEventListener(k,f){ this.on[k]=f; },focus(){ made.focus=id; }};
const choices=[...box.matchAll(/data-c="(\w+)"/g)].map(x=>x[1]);
const context=vm.createContext({console,Date,String,
 $:q=>q==='#ask'?el('#ask'):el(q), $$:q=>choices.map(c=>Object.assign(el(`[data-c=${c}]`),{dataset:{c}})), requestAnimationFrame:f=>f(), setTimeout:f=>f(), clearTimeout(){}, q:encodeURIComponent,
 api:async(path,init)=>{ asked.push(init.json?[path,init.json]:[path]); if(fails) throw new Error('no'); return {}; }, fail:()=>said.push('red'), pollSoon:()=>said.push('look again'),
});
const run=code=>vm.runInContext(code,context);
run('function esc(s) { return String(s).replace(/[&<>"]/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", \'"\': "&quot;" }[c])); }');
run(part('function fmtSize(n)','\n')); run(part('const fmtWhen = ','\n')); run(part('const baseName = ','\n'));
run('let pollSequence=7, appliedPoll=3');
run(part('const askEl = $("#ask")','/* operation bar on This PC'));
const text=h=>h.replace(/<[^>]+>/g,'|').replace(/\|+/g,'|');
const same=(a,b)=>assert.equal(JSON.stringify(a),JSON.stringify(b));
const ask=(more={},count=3)=>{ context.t={id:'j 1',count,conflict:{name:'a & b.txt',dest_dir:'D:\\Work\\Plans',is_dir:false,dst_is_dir:false,src_size:2048,dst_size:3,src_mtime:1750000000,dst_mtime:0,no_replace:null,...more}}; run('askConflict(t)'); };
const click=async c=>{ asked.length=said.length=0; await made[`[data-c=${c}]`].on.click(); };
(async()=>{
 // The same choices in the same order as on the iPhone.
 assert.deepEqual(choices,['keep','skip','replace','stop']); assert.ok(box.includes('Do this for all'));
 ask();
 assert.equal(made['#askT'].textContent,'Name already exists'); assert.equal(made['#ask'].hidden,false);
 assert.equal(text(made['#askP'].innerHTML),'“a &amp; b.txt” already exists in |Plans|. Replace overwrites it. Keep both adds a number to the new copy.');
 const when=run('fmtWhen(1750000000)'); assert.ok(/\d{1,2}[:.]\d{2}/.test(when),when);
 assert.equal(text(made['#askRows'].innerHTML),`|New|2 KB · ${when}|There|3 bytes|`,'a date that is not known is left out');
 assert.equal(made['#askAll'].checked,false); assert.equal(made['#askAllRow'].hidden,false); assert.equal(made['[data-c=replace]'].hidden,false);
 assert.equal(made.focus,'[data-c=keep]','Enter never replaces by itself');
 // The switch counts for the answer, and is off again at the next question.
 made['#askAll'].checked=true; await click('replace');
 same(asked,[['/_nx_ui/jobs/answer?id=j%201',{choice:'replace',all:true}]]); assert.equal(made['#ask'].hidden,true);
 ask({dst_is_dir:true,no_replace:"A folder with this name is there, so a file can't replace it."});
 assert.equal(made['#askAll'].checked,false); assert.equal(made['[data-c=replace]'].hidden,true);
 assert.ok(made['#askP'].innerHTML.includes("a file can't replace it. Keep both")); assert.ok(text(made['#askRows'].innerHTML).endsWith('|There|Folder|'));
 await click('skip'); same(asked,[['/_nx_ui/jobs/answer?id=j%201',{choice:'skip',all:false}]]);
 // One file alone has no switch. Stop ends the copy and answers nothing.
 ask({dest_dir:'/'},1); assert.equal(made['#askAllRow'].hidden,true); assert.ok(made['#askP'].innerHTML.includes('<b>this place</b>'));
 await click('stop'); same(asked,[['/_nx_ui/jobs/control?id=j%201&action=cancel']]);
 // An answer that didn't arrive: the window says so, and the next look asks again.
 ask(); fails=true; await click('keep'); assert.deepEqual(said,['red','look again']); fails=false; ask(); assert.equal(made['#ask'].hidden,false);
 // What was asked for before the answer still has the old question in it, so it isn't shown again.
 await click('keep'); assert.equal(run('appliedPoll'),7);
 // Two questions quickly after each other, with real time: the second one stays until it is answered, and one tap answers one question.
 const wait=ms=>new Promise(r=>setTimeout(r,ms)); let arrive; context.setTimeout=setTimeout; context.clearTimeout=clearTimeout;
 const engine=context.api; context.api=async(path,init)=>{ await engine(path,init); await new Promise(r=>arrive=r); };
 ask({name:'one.txt'}); asked.length=0; const first=made['[data-c=keep]'].on.click(), twice=made['[data-c=keep]'].on.click(); await 0; assert.equal(asked.length,1,'one tap answers one question'); arrive(); await first; await twice;
 await wait(150); ask({name:'two.txt'}); assert.ok(made['#askP'].innerHTML.includes('two.txt')); await wait(200); assert.equal(made['#ask'].hidden,false,'the end of the first question took the second one along');
 const second=made['[data-c=skip]'].on.click(); await 0; arrive(); await second; same(asked.at(-1),['/_nx_ui/jobs/answer?id=j%201',{choice:'skip',all:false}]); await wait(260); assert.equal(made['#ask'].hidden,true);
 console.log('test_name_question87: the question, its switch, Stop and two at once are right');
})().catch(e=>{ console.error(e); process.exit(1); });
