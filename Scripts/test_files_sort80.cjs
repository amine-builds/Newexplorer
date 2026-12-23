// Build 80 (NX080-04). Run from the repository root with node Scripts/test_files_sort80.cjs.
// The iPhone's files in Companion sort like This PC: real sorting, menu and listing code from app.js, a mock
// iPhone and a mock list. Never sends network requests.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const source = fs.readFileSync(process.argv[2] || 'Companion/ui/app.js', 'utf8').replace(/\r\n/g, '\n');
function part(first, next) {
  const a = source.indexOf(first), b = source.indexOf(next, a + first.length);
  assert.ok(a >= 0 && b > a, first);
  return source.slice(a, b);
}
const snippet = [
  part('const ext =', '\n') + '\n',
  part('const byName =', 'function setSort('),
  part('const MB =', 'function paneMenu('),
  part('class ApiError', 'const phone =') + 'const phone = p => "/api/iphone" + p;',
  part('const FI =', 'const VIEW_IMG ='),
  part('async function listingRead(', 'function clearListingRetry('),
  part('function fiInvalidate(', 'function fiTarget('),
  part('async function fiLoad(', 'const fiRefresh ='),
  part('async function fiDoSearch(', 'function fiSelUI('),
  part('function fiMenu(', 'fiList.addEventListener("contextmenu"'),
  part('fiList.addEventListener("contextmenu"', '\n// Build 80 (NX080-04): ⋯ at the end'),
].join('\n');
const mocks = `
let vFiles = null, listingRetry = null, rows = [], saved = [], listings = {}, searches = {}, menu = null;
const noop = () => {}, anim = () => ({ finished: Promise.resolve() });
const clearListingRetry = noop, listingFailed = () => false, fiSelUI = noop, toast = noop, sfx = noop,
  phoneLinked = () => true, phoneOk = () => true, phoneFail = e => { throw e; }, fiCrumbsHTML = noop,
  closeMenu = noop, fiOpen = noop, saveFiles = noop, fiRename = noop, fiDelete = noop, fiRefresh = noop;
const fiZip = {}, fiNew = {}, fiUp = {}, ws = { getBoundingClientRect: () => ({ left: 0, top: 0 }) };
const fiSearch = { value: '' };
let UIS = {};
const persist = () => saved.push(JSON.parse(JSON.stringify(UIS)));
const node = i => { const c = new Set(); return { dataset: { i: String(i) }, style: {}, classList: { add: x => c.add(x), remove: x => c.delete(x), contains: x => c.has(x) } }; };
const fiList = { getAnimations: () => [], querySelector: () => null, addEventListener: (type, fn) => { fiList['on' + type] = fn; } };
const $$ = sel => sel === '.row.sel' ? rows.filter(r => r.classList.contains('sel')) : rows;
const $ = () => null;
function fiRender(items) { FI.view = items; rows = items.map((_, i) => node(i)); }
const document = { createElement: () => ({ setAttribute: noop, addEventListener: (_, fn) => { menu.click = fn; }, set innerHTML(v) { menu.html = v; } }) };
function placeMenu() {}
const ST = null, asked = [];
async function fetch(path) {
  const a = new URLSearchParams(path.split('?')[1]); asked.push(path.split('?')[0]);
  const body = path.includes('/files/search?') ? { results: searches[a.get('q')] } : { scope: 'S', entries: listings[a.get('path')] };
  return { ok: true, status: 200, headers: { get: () => 'application/json' }, json: async () => body };
}
const names = () => FI.view.map(i => i.name);
const select = (...n) => rows.forEach((r, i) => { if (n.includes(FI.view[i].name)) r.classList.add('sel'); });
const selected = () => fiSelItems().map(i => i.name);
function press(action) { menu = {}; fiMenu([], 10, 10); assert(menu.html.includes('data-a="' + action + '"'), menu.html); menu.click({ target: { closest: () => ({ dataset: { a: action } }) } }); }
`;
const tests = `
(async () => {
  const e = (name, dir, size, mtime) => ({ name, path: '/' + name, is_dir: dir, size, mtime });
  listings['/'] = [e('b.txt', false, 30, 300), e('Zeta', true, 0, 50), e('a.png', false, 10, 900),
                   e('c.mp4', false, 999, undefined), e('Alpha', true, 0, 800), e('d', false, undefined, 100)];
  listings['/Zeta'] = [e('y.txt', false, 5, 5), e('x.txt', false, 50, 1)];
  Object.assign(FI, { root: 'R', ready: true });
  await fiLoad('/', 1, false);
  assert.deepEqual(names(), ['Alpha', 'Zeta', 'a.png', 'b.txt', 'c.mp4', 'd'], 'Name first, folders on top');
  // The menu of the empty list has the shared Sort by lines with the check and the arrow.
  menu = {}; fiMenu([], 0, 0);
  assert.ok(menu.html.includes('Sort by') && menu.html.includes('<span class="ck">✓</span>Name<span class="dir">↑</span>'), menu.html);
  // Build 80 (R1-11): with a selection, a right-click on an empty place opens the folder's menu; the selection stays.
  select('a.png'); menu = {};
  fiList.oncontextmenu({ preventDefault: noop, target: { closest: () => null }, clientX: 5, clientY: 5 });
  assert.ok(menu.html.includes('Sort by') && !menu.html.includes('data-a="delete"'), menu.html);
  assert.deepEqual(selected(), ['a.png'], 'selection kept after a right-click on an empty place');
  // A right-click on the selected row still opens the selection's menu.
  menu = {}; fiList.oncontextmenu({ preventDefault: noop, target: { closest: () => rows[names().indexOf('a.png')] }, clientX: 5, clientY: 5 });
  assert.ok(menu.html.includes('data-a="delete"') && !menu.html.includes('Sort by'), menu.html);
  rows.forEach(r => r.classList.remove('sel'));
  select('b.txt', 'Zeta');
  const order = { };
  press('sort-date'); order.dateDesc = names();
  assert.deepEqual(UIS.filesSort, { key: 'date', desc: true }, 'Date starts with the newest');
  assert.deepEqual(order.dateDesc, ['Alpha', 'Zeta', 'a.png', 'b.txt', 'd', 'c.mp4'], 'no date sorts as the oldest');
  assert.deepEqual(selected().sort(), ['Zeta', 'b.txt'], 'selection kept by path');
  press('sort-date'); assert.deepEqual(names(), ['Zeta', 'Alpha', 'c.mp4', 'd', 'b.txt', 'a.png'], 'second click turns it round');
  assert.deepEqual(UIS.filesSort, { key: 'date', desc: false });
  press('sort-size'); assert.deepEqual(names(), ['Zeta', 'Alpha', 'c.mp4', 'b.txt', 'a.png', 'd'], 'Size starts with the largest, no size last; ties by name in the same direction, as in This PC');
  press('sort-size'); assert.deepEqual(names(), ['Alpha', 'Zeta', 'd', 'a.png', 'b.txt', 'c.mp4']);
  press('sort-kind'); assert.deepEqual(names(), ['Alpha', 'Zeta', 'd', 'c.mp4', 'a.png', 'b.txt'], 'Kind by extension, ascending first');
  press('sort-kind'); assert.deepEqual(names(), ['Zeta', 'Alpha', 'b.txt', 'a.png', 'c.mp4', 'd']);
  press('sort-name'); assert.deepEqual(names(), ['Alpha', 'Zeta', 'a.png', 'b.txt', 'c.mp4', 'd']);
  press('sort-name'); assert.deepEqual(names(), ['Zeta', 'Alpha', 'd', 'c.mp4', 'b.txt', 'a.png']);
  assert.deepEqual(selected().sort(), ['Zeta', 'b.txt'], 'selection kept through every order');
  // The iPhone is asked nothing while sorting; the order is saved on its own.
  assert.equal(asked.length, 1, 'only the first listing went to the iPhone');
  assert.ok(saved.length >= 8 && saved.every(s => !('files' in s) || s.files.root === 'R'));
  // Kept after opening another folder.
  press('sort-size');
  await fiLoad('/Zeta', 1, true);
  assert.deepEqual(names(), ['x.txt', 'y.txt'], 'order kept in another folder');
  // Kept after a search, and a sort while searching sorts only the results.
  searches['tx'] = [e('small.txt', false, 1, 1), e('Dir', true, 0, 0), e('big.txt', false, 100, 2)];
  fiSearch.value = 'tx'; await fiDoSearch();
  assert.deepEqual(names(), ['Dir', 'big.txt', 'small.txt'], 'search results in the saved order');
  select('small.txt');
  press('sort-size'); assert.deepEqual(names(), ['Dir', 'small.txt', 'big.txt']);
  assert.deepEqual(selected(), ['small.txt']);
  assert.deepEqual(FI.items.map(i => i.name), ['y.txt', 'x.txt'], 'the folder behind the search is sorted too');
  // A short search filters the sorted folder.
  fiSearch.value = 'x'; await fiDoSearch(); assert.deepEqual(names(), ['y.txt', 'x.txt']);
  fiSearch.value = '';
  // Another iPhone clears UIS.files, never the order; an unknown saved key falls back to Name.
  delete UIS.files; assert.deepEqual(fiSort(), { key: 'size', desc: false });
  for (const bad of [{ key: 'constructor', desc: true }, { key: 'weird' }, { key: 3 }, 'size', null]) {
    UIS.filesSort = bad; assert.deepEqual(fiSort(), { key: 'name', desc: false }, JSON.stringify(bad));
  }
  UIS.filesSort = { key: 'nonsense', desc: true };
  await fiLoad('/', 1, false);
  assert.deepEqual(names(), ['Alpha', 'Zeta', 'a.png', 'b.txt', 'c.mp4', 'd'], 'unknown key sorts by Name');
  // Choosing an order before anything is listed only saves it.
  FI.ready = false; FI.view = []; rows = [];
  press('sort-date'); assert.deepEqual(UIS.filesSort, { key: 'date', desc: true }); assert.equal(rows.length, 0);
  return 'ok';
})()`;
const context = { URLSearchParams, AbortSignal, setTimeout, clearTimeout, assert, console };
vm.runInNewContext(mocks + '\n' + snippet + '\nglobalThis.done = ' + tests, context);
context.done.then(r => { assert.equal(r, 'ok'); console.log('FILES SORT OK: four orders both ways, folders first, selection, empty-place menu, folders, search, fallback'); })
  .catch(e => { console.error(e); process.exitCode = 1; });
