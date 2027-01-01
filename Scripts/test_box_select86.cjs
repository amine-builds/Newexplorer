// Run from the repository root with node Scripts/test_box_select86.cjs.
// Build 86: select with the mouse in This PC and iPhone Files. A box begins anywhere in a row that isn't the icon or the name, and the list
// scrolls when the mouse reaches its edge. Real window code, a list that is made up.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const source = fs.readFileSync(process.argv[2] || 'Companion/ui/app.js', 'utf8').replace(/\r\n/g,'\n');
const css = fs.readFileSync('Companion/ui/app.css', 'utf8');
function part(first, next) { const a=source.indexOf(first), b=source.indexOf(next,a+first.length); assert.ok(a>=0 && b>a,first); return source.slice(a,b); }

const H=40, SEE=400, LEFT=100, TOP=200, WIDE=500;
let frames=[];
const classes=(...all)=>{ const s=new Set(all); return {contains:c=>s.has(c),add:c=>s.add(c),remove:c=>s.delete(c),toggle:(c,on)=>{ on?s.add(c):s.delete(c); return on; }}; };
/* A list of rows, each 40 pixels high, of which 10 can be seen. `part` says on what the mouse is: 'icon', 'name', 'free', 'input' or 'tile'. */
function world({files,count=50}) {
 const on={}, listeners=t=>({addEventListener:(k,f)=>{ (on[t+k]||=new Set()).add(f); },removeEventListener:(k,f)=>on[t+k]?.delete(f)});
 const list={scrollLeft:0,top:0,get scrollTop(){ return this.top; },set scrollTop(v){ const was=this.top; this.top=Math.max(0,Math.min(count*H-SEE,Math.round(v))); if(was!==this.top) for(const f of on.listscroll||[]) f(); },
  closest:q=>q==='.scroll-y'?list:null,contains:()=>true,getBoundingClientRect:()=>({left:LEFT,top:TOP,right:LEFT+WIDE,bottom:TOP+SEE}),...listeners('list')};
 const rows=Array.from({length:count},(_,i)=>({i,dataset:{i:String(i)},draggable:files,classList:classes('row'),matches:q=>q==='.row',
  getBoundingClientRect:()=>({left:LEFT,right:LEFT+WIDE,top:TOP+i*H-list.top,bottom:TOP+(i+1)*H-list.top})}));
 const area={...listeners('area'),setPointerCapture(){}};
 const boxes=[];
 const c=vm.createContext({Math,Set,Date,Object,$$:(q,root)=>root===list?rows.filter(()=>q.includes('.row')):[],requestAnimationFrame:f=>frames.push(f),cancelAnimationFrame:n=>{ frames[n-1]=null; },
  document:{createElement:()=>({style:{},className:''}),body:{appendChild:b=>{ b.parentNode={removeChild:()=>boxes.splice(boxes.indexOf(b),1)}; boxes.push(b); }}}});
 vm.runInContext(part('let boxEnded = 0;','boxSelect(panesEl, ".row,.thumb"'),c);
 c.area=area; c.rootOf=()=>list; let told=0; c.done=()=>{ told++; }; vm.runInContext('boxSelect(area, ".row,.thumb", rootOf, done)',c);
 const fire=(k,e)=>{ for(const f of [...(on['area'+k]||[])]) f(e); };
 const draw=(n=1)=>{ for(let i=0;i<n;i++){ const now=frames; frames=[]; now.forEach(f=>f&&f()); } };
 const at=(row,part)=>({matches:()=>false,closest(q){
  if(part==='input') return q.startsWith('input')||q.includes('.row,')||q==='.row'?rows[row]:null;
  if(q.startsWith('input')) return null;
  if(q==='.row,.thumb') return part==='tile'?{matches:x=>x==='.thumb',draggable:true}:row===null?null:rows[row];
  return q.includes('.nm')&&(part==='icon'||part==='name')?{}:null; }});
 return {rows,list,boxes,draw,told:()=>told,sel:()=>rows.filter(r=>r.classList.contains('sel')).map(r=>r.i),justEnded:()=>vm.runInContext('boxJustEnded()',c),
  down:(row,part,x,y,more={})=>fire('pointerdown',{button:0,pointerId:1,pointerType:'mouse',clientX:x,clientY:y,target:at(row,part),...more}),
  move:(x,y)=>{ fire('pointermove',{clientX:x,clientY:y}); draw(); }, up:()=>fire('pointerup',{}), idle:()=>frames.filter(Boolean).length};
}
const y=row=>TOP+row*H+H/2, seq=(a,b)=>Array.from({length:b-a+1},(_,i)=>a+i);
let n=0; const done=what=>{ n++; if(process.env.LOUD) console.log(what); };

// 1. A row is as wide as the whole list, so a full folder had no empty place. From its free part a box begins, and the file isn't dragged.
{
 const w=world({files:true}); w.down(2,'free',450,y(2)); assert.equal(w.rows[2].draggable,false,'or Chromium drags the file'); w.move(300,y(5)); assert.deepEqual(w.sel(),[2,3,4,5]);
 w.move(300,y(3)); assert.deepEqual(w.sel(),[2,3],'it gets smaller too'); w.up(); assert.deepEqual([w.rows[2].draggable,w.boxes.length,w.told(),w.justEnded()],[true,0,1,true]); done('free part');
}
// 2. On the icon and on the name the file is dragged, and no box begins. The rename field and the tiles stay as they were.
for(const part of ['icon','name','input','tile']) {
 const w=world({files:true}); w.down(2,part,130,y(2)); w.move(130,y(5)); w.up(); assert.deepEqual([w.sel(),w.rows[2].draggable,w.told()],[[],true,0],part); done(part);
}
// 3. In iPhone Files nothing is dragged out of the list, so a box begins on the icon and the name too, and the rows stay as they are.
for(const part of ['icon','name','free']) { const w=world({files:false}); w.down(1,part,130,y(1)); w.move(200,y(3)); w.up(); assert.deepEqual([w.sel(),w.rows[1].draggable],[[1,2,3],false],part); done('iPhone '+part); }
// 4. A click, also a slightly shaky one, is a click: nothing is selected here, and the click that follows counts.
{ const w=world({files:true}); w.down(4,'free',450,y(4)); w.move(452,y(4)+2); w.up(); assert.deepEqual([w.sel(),w.boxes.length,w.told(),w.justEnded(),w.rows[4].draggable],[[],0,0,false,true]); done('click'); }
// 5. Ctrl adds to what is selected.
{ const w=world({files:true}); for(const i of [0,3]) w.rows[i].classList.add('sel'); w.down(2,'free',450,y(2),{ctrlKey:true}); w.move(300,y(4)); w.up(); assert.deepEqual(w.sel(),[0,2,4]); done('ctrl'); }
// 6. At the lower edge the list scrolls by itself, for as long as the mouse stays there, and what has left at the top stays selected.
{
 const w=world({files:true}); w.down(3,'free',450,y(3)); w.move(300,TOP+SEE+20); w.draw(15); const on=w.sel(); assert.ok(w.list.scrollTop>100 && on[0]===3 && on.length>10,`${w.list.scrollTop} ${on}`); assert.deepEqual(on,seq(3,on.at(-1)));
 const b=w.boxes[0].style; assert.ok(parseFloat(b.top)>=TOP && parseFloat(b.top)+parseFloat(b.height)<=TOP+SEE,'the box is drawn only over the list');
 w.draw(500); assert.deepEqual([w.list.scrollTop,w.sel()],[50*H-SEE,seq(3,49)],'down to the last one'); assert.equal(w.idle(),0,'and then nothing works on');
 // Back into the list: it stops. Then up at the other edge.
 w.move(300,TOP+SEE/2); const t=w.list.scrollTop; w.draw(20); assert.equal(w.list.scrollTop,t); w.move(300,TOP-50); w.draw(500); assert.deepEqual([w.list.scrollTop,w.sel()],[0,[0,1,2,3]]); w.up(); assert.equal(w.idle(),0); done('edge');
}
// 7. The wheel scrolls during a box as well.
{ const w=world({files:true}); w.down(1,'free',450,y(1)); w.move(300,y(4)); w.list.scrollTop=5*H; w.draw(); assert.deepEqual(w.sel(),seq(1,9)); w.up(); done('wheel'); }
// 8. A finger scrolls the list and draws no box over rows. The right button does nothing here.
{ const w=world({files:true}); w.down(1,'free',450,y(1),{pointerType:'touch'}); w.move(300,y(4)); w.up(); w.down(1,'free',450,y(1),{button:2}); w.move(300,y(4)); w.up(); assert.deepEqual([w.sel(),w.told()],[[],0]); done('touch'); }
// 9. The name is only as wide as its words, and the field for a new name as wide as before.
{ assert.ok(source.includes('<div class="nm" style="white-space: nowrap')); assert.ok(css.includes('.row .nm{width:fit-content;max-width:100%}.row .nm:has(.ren){width:auto}')); assert.ok(source.includes('".row>div:first-child,.row .nm"')); done('name'); }
console.log(`Select with the mouse: ${n} of 14.`); assert.equal(n,14);
