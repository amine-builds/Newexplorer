// Build 79: the window's transfer rows and its folder for "Send to iPhone", run on the real code of app.js.
// A word the window doesn't know must never end a row, and every control must ask the engine for the right thing.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const source = fs.readFileSync(__dirname + '/../Companion/ui/app.js', 'utf8');
function part(first, next) {
  const a = source.indexOf(first), b = source.indexOf(next, a);
  assert.ok(a >= 0 && b > a, first);
  return source.slice(a, b);
}

// A few elements are enough: the row code only sets text, classes and attributes.
function element() {
  const kids = {};
  const el = { hidden: false, textContent: '', title: '', innerHTML: '', dataset: {}, style: {}, attrs: {}, className: '',
    classes: new Set(),
    setAttribute(k, v) { this.attrs[k] = v; },
    querySelector(s) { return kids[s] ||= element(); },
    remove() {}, offsetHeight: 10, offsetWidth: 10 };
  el.classList = { add: (...c) => c.forEach(x => el.classes.add(x)), remove: (...c) => c.forEach(x => el.classes.delete(x)),
    contains: c => el.classes.has(c), toggle: (c, on) => (on ?? !el.classes.has(c)) ? el.classes.add(c) : el.classes.delete(c) };
  return el;
}

const context = vm.createContext({ console, setTimeout: () => 0, clearTimeout() {}, assert, element });
vm.runInContext(`
  const calls = [], toasts = [];
  let refuse = null, engine = {}, listed = [];
  const SVG = { pause: 'pause', play: 'play', x: 'x', retry: 'retry', chk: 'chk' };
  const q = encodeURIComponent, TRM = new Map(), FILE_KINDS = new Set(["copy", "move"]);
  let ST = { shared_root: 'C:/Shared' }, OPID = null, trCount = element(), trSec = element(), looks = 0, cbStat = element();
  const baseName = p => String(p).split('/').pop(), fmtSpeed = b => b + ' B/s', sfx = () => {}, pollSoon = () => {}, showOp = () => {}, askConflict = () => {}, homeLook = () => { looks++; }, pillTransfer = () => {};
  const acts = [], went = [], esc = x => String(x), homeOpen = path => went.push(path), phoneShow = (root, folder) => went.push(root + ' ' + folder);
  const toast = (kind, text, act) => { toasts.push(text); acts.push(act); }, fail = e => toasts.push('ERROR ' + e.message);
  const makeTrRow = t => { const el = element(); return { el, name: element(), stat: element(), bar: element(), t }; };
  async function api(path, o) { calls.push(path); if (refuse) { const e = Error(refuse); e.status = 409; throw e; } return {}; }
  async function listingRead(path) { listed.push(path); if (engine.error) throw engine.error; return engine.list; }
  const fiMay = () => true, fiNo = () => '', fiLevel = () => {}, phoneOk = () => true, phoneFail = e => toasts.push('PHONE ' + e.message), fiEntry = e => e;
  const FI = { ready: false, root: '', scope: '', epoch: 1, path: '/', items: [] };
`, context);
for (const [a, b] of [
  ['function groupOf(t) {', '// Build 75 (NX075-08)'],
  ['const PHASES = {', 'function trIcon(t)'],
  ['async function trControl(', 'function trRemove('],
  ['function trRemove(', '// One sound per real state change'],
  ['// One sound per real state change', 'let pollT = 0'],
  ['function fiTarget() {', 'async function loadRoots('],
  ['async function sendTarget() {', 'async function sendToIphone('],
]) vm.runInContext(part(a, b), context);

vm.runInContext(`(async () => {
  const save = (state, more = {}) => ({ key: 's1', src: 'save', id: 's1', kind: 'save', name: 'film.mov', index: 1, count: 1, bytes: 50, total: 100, speed: 0,
    phase: state, state: normState(state), reason: '', note: '', can_pause: false, ...more });
  const job = (state, more = {}) => ({ key: 'jj1', src: 'job', id: 'j1', kind: 'upload', label: 'Sending', name: 'a', index: 1, count: 2, bytes: 1, total: 2, speed: 0,
    phase: state, state: normState(state), pause: 'now', ...more });
  const row = k => TRM.get(k), first = r => r.el.querySelector('.tp');

  // Every state of a save, also one from a later build, keeps the row; only an end finishes it.
  for (const s of ['preparing','copying','reconnecting','switching','pausing','paused','finishing','verifying','publishing','cancelling','some_later_word','copying']) {
    ingest([save(s)]);
    assert.ok(row('s1') && !row('s1').ended && !row('s1').gone, s);
    assert.ok(ACTIVE.has(row('s1').t.state), s);
  }
  for (const s of ['running','pausing','paused','conflict','some_later_word','running']) {
    ingest([save('copying'), job(s)]);
    assert.ok(!row('jj1').ended, s);
  }

  // Pause and Resume of a save go to the save, those of a job to the job.
  ingest([save('copying', { can_pause: true }), job('running')]);
  assert.equal(first(row('s1')).attrs['aria-label'], 'Pause');
  await trControl(row('s1'), 'pause'); await trControl(row('jj1'), 'pause');
  assert.deepEqual(calls.splice(0), ['/_nx_ui/transfer/pause?id=s1', '/_nx_ui/jobs/control?id=j1&action=pause']);
  ingest([save('pausing'), job('pausing')]);
  assert.equal(row('s1').stat.textContent.startsWith('Pausing…'), true);
  await trControl(row('s1'), 'pause'); await trControl(row('jj1'), 'pause');
  assert.deepEqual(calls.splice(0), ['/_nx_ui/transfer/resume?id=s1', '/_nx_ui/jobs/control?id=j1&action=resume']);

  // Standing still for a reason: the right words, the right button, the buttons in sight and one message.
  for (const [reason, label, action, words] of [['away','Resume','resume','50% · Paused · iPhone not reachable'], ['changed','Start again','again','50% · Paused · changed on the iPhone'],
      ['check','Check again','resume','Copied · not checked yet'], ['asked','Resume','resume','50% · Paused']]) {
    const note = reason === 'asked' ? '' : 'Why: ' + reason;
    toasts.length = 0;
    ingest([save('paused', { reason, note })]); ingest([save('paused', { reason, note })]);
    assert.equal(row('s1').stat.textContent, words);
    assert.equal(first(row('s1')).attrs['aria-label'], label);
    assert.ok(row('s1').el.classes.has('show-ctl'));
    assert.deepEqual(toasts, note ? [note] : []);
    await trControl(row('s1'), 'pause');
    assert.deepEqual(calls.splice(0), ['/_nx_ui/transfer/' + action + '?id=s1']);
  }

  // No button where a pause would break something or change a result, or where nothing is left to wait for.
  for (const [t, shown] of [[save('verifying'), false], [save('copying', { can_pause: true }), true], [job('running', { pause: 'no' }), false],
      [job('running', { pause: 'item', index: 1 }), true], [job('running', { pause: 'item', index: 2 }), false]]) {
    assert.equal(!!pauseOf(t), shown, JSON.stringify(t));
  }

  // Cancelled here or on the iPhone: it says so until the engine has ended it, and offers no Pause.
  ingest([save('copying', { can_pause: true, cancelling: true })]);
  assert.equal(row('s1').stat.textContent, 'Cancelling…');
  assert.ok(first(row('s1')).hidden && !row('s1').ended);

  // Too late: the engine's own words, not an error, and the row lives on until the engine ends it.
  refuse = 'Too late to cancel: the file is already saved.'; toasts.length = 0;
  ingest([save('publishing')]);
  await trControl(row('s1'), 'cancel');
  assert.deepEqual(toasts, [refuse]); refuse = null;
  const before = looks;
  ingest([save('done')]);
  assert.ok(row('s1').ended);
  // Build 87: the free space is looked at once after the end, and the card is there as long as there is a row.
  ingest([save('done')]); assert.equal(looks, before + 1);
  assert.equal(trSec.hidden, false); const rows = [...TRM]; TRM.clear(); trCountText(); assert.equal(trSec.hidden, true); rows.forEach(([k, r]) => TRM.set(k, r));

  // Send to iPhone: the open folder if it can take files, else NewExplorer's own files.
  engine.list = { scope: 'own', entries: [] };
  assert.deepEqual({ ...await sendTarget() }.root, 'app_files');
  Object.assign(FI, { ready: true, root: 'on_my_iphone', scope: '' });           // the list of places is open
  let t = await sendTarget(); assert.equal(t.root + t.folder + t.scope, 'app_files/own');
  Object.assign(FI, { root: 'place', scope: 'open', path: '/Docs' });            // a real folder is open
  listed.length = 0; t = await sendTarget(); assert.equal(t.root + t.folder + t.scope, 'place/Docsopen'); assert.equal(listed.length, 0);
  Object.assign(FI, { scope: '' }); toasts.length = 0;
  engine.error = Object.assign(Error('off'), { status: 400 });                   // App files aren't shared
  assert.equal(await sendTarget(), null); assert.equal(toasts.length, 1);
  // Build 87: the end of a copy in words, and the folder it went to. Work of another kind says Done, and what ended before the window looked says nothing.
  const ended = (id, kind, result, state = 'done') => { const t = job(state, { key: 'j' + id, id, kind, result }); toasts.length = acts.length = went.length = 0; quietPoll = false;
    ingest([{ ...t, state: 'running', phase: 'running', result: null }]); ingest([t]); return { said: toasts.slice(), act: acts[0], row: row('j' + id).stat.innerHTML.replace(/<[^>]+>/g, '') }; };
  for (const [kind, result, words, place] of [
    ['copy', { files: 8, skipped: 2, dest: 'D:/Plans' }, '8 copied, 2 skipped', 'D:/Plans'], ['move', { files: 1, skipped: 0, dest: 'D:/Plans' }, '1 moved', 'D:/Plans'],
    ['copy', { files: 0, skipped: 3, dest: 'D:/Plans' }, '3 skipped', 'D:/Plans'], ['copy', { files: 0, skipped: 0, dest: 'D:/Plans' }, '0 copied', 'D:/Plans'],
    ['upload', { files: 4, skipped: 1, root: 'app_files', folder: '/Plans' }, '4 copied, 1 skipped', 'app_files /Plans'], ['upload', { files: 4, root: 'app_files' }, '4 copied', 'app_files /'],
  ]) {
    const e = ended('e' + words + kind, kind, result);
    assert.deepEqual([e.said, e.act.label, e.row], [[words], 'Show in folder', 'chk' + words]);
    e.act.run(); assert.deepEqual(went, [place]);
  }
  assert.deepEqual([ended('z1', 'zip', { path: 'D:/a.zip' }).said, ended('z2', 'zip', { path: 'D:/a.zip' }).row], [[], 'chkDone']);
  assert.deepEqual(ended('f1', 'copy', null, 'failed').said, []);
  toasts.length = 0; quietPoll = true; ingest([job('done', { key: 'jq', id: 'q', kind: 'copy', result: { files: 2, skipped: 0, dest: 'D:/' } })]); assert.deepEqual(toasts, []);
})()`, context).then(() => console.log('transfer rows: ok'), e => { console.error(e); process.exit(1); });
