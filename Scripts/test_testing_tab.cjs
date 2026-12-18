#!/usr/bin/env node
// Build 76 (B76-04, B76-14): renders the PC Testing tab from the real JSON the Rust Companion makes.
//   node Scripts/test_testing_tab.cjs                 runs the two Rust tests that write the samples
//   node Scripts/test_testing_tab.cjs RUNS.json OPT.json   uses samples written earlier
// RUNS.json is Testing::json() after a benchmark and an Auto optimize (testing.rs,
// NX_WRITE_TESTING_SAMPLE); OPT.json is Optimizer::to_json() with one retried run (optimize.rs,
// NX_WRITE_OPTIMIZE_SAMPLE). Only the iPhone limits and target are written here by hand.
"use strict";
const fs = require("fs"), path = require("path"), os = require("os"), vm = require("vm"), assert = require("assert");
const { execFileSync } = require("child_process");
const root = path.resolve(__dirname, "..");

let [runsPath, optPath] = process.argv.slice(2);
if (!runsPath || !optPath) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "nx-tab-"));
  runsPath = path.join(dir, "runs.json"); optPath = path.join(dir, "opt.json");
  const env = { ...process.env, NX_WRITE_TESTING_SAMPLE: runsPath, NX_WRITE_OPTIMIZE_SAMPLE: optPath };
  for (const t of ["b76_14_history_is_newest_first_and_the_tab_payload_is_real", "b76_04_the_tab_payload_is_the_real_shape"])
    execFileSync("cargo", ["test", "--locked", "--quiet", t], { cwd: path.join(root, "Companion"), env, stdio: ["ignore", "ignore", "inherit"] });
}
const runs = JSON.parse(fs.readFileSync(runsPath, "utf8"));
const opt = JSON.parse(fs.readFileSync(optPath, "utf8"));

const src = fs.readFileSync(path.join(root, "Companion/ui/app.js"), "utf8");
const a = src.indexOf("const tEl = id =>"), b = src.indexOf('tEl("tAdv").addEventListener');
assert.ok(a > 0 && b > a, "Testing tab code not found in app.js");
// B76-14: Clear asks first.
assert.match(src, /tEl\("tClear"\)\.addEventListener\("click", async \(\) => \{ if \(await confirmDlg\(/);

const els = {};
function el(id) { return els[id] || (els[id] = { id, textContent: "", innerHTML: "", checked: false, value: "", dataset: {}, hidden: false, disabled: false, classList: { toggle() {} }, firstChild: { textContent: "" } }); }
const ctx = { $: s => el(s.replace("#", "")), sp: {}, esc: s => String(s).replace(/[&<>"]/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" })[c]),
  fmtSize: n => n + " B", ST: { version: "2.0.76", iphone_version: "2.0.76" }, NATIVE: { build: "" }, api: async () => ({}), toast() {}, fail(e) { throw e; }, console };
vm.createContext(ctx);
vm.runInContext(src.slice(a, b) + ";this.testRender=testRender;this.TST=TST;", ctx);

const MIB = 1 << 20;
const lim = { engine: "pc_upload_v2", default_chunk: 4 * MIB, default_workers: 4, chunks: [MIB, 2 * MIB, 4 * MIB], workers: [2, 4], adaptive: true,
  not_offered: [], fixed_reason: null, budget: 192 * MIB, default_peak: 9 * 4 * MIB };
const works = ["screen_one", "confirm_one", "screen_batch", "confirm_batch"].map(id => ({ id, title: id, stage: id.split("_")[0], files: 1, each: MIB, folders: 0, bytes: MIB,
  workload: id.endsWith("one") ? "one" : "batch", confirm: id.startsWith("screen") ? id.replace("screen", "confirm") : null, space: MIB }));
const target = { ok: true, route: "usb", limits: lim,
  one: { profile: { chunk: "default", workers: "default" }, source: "default", saved: null, fell_back: false },
  batch: { profile: { chunk: "default", workers: "default" }, source: "default", saved: null, fell_back: true } };
function render(j) { ctx.TST.j = j; ctx.TST.sig = ""; el("tWork").value = "screen_one"; el("tOptWork").value = "screen_batch"; ctx.testRender(); }
const base = { owner: "pc", advanced: false, saved_count: 1, target, workloads: works, budget: { cap: 192 * MIB, used: 0, high: 0, waits: 0 }, not_here: [], optimize_budget: { one: [5, 50], batch: [6, 52] } };

// 1. Real runs: newest first in history, recommendation previewed, Apply explained.
render({ ...base, runs });
const hist = els.tHist.innerHTML;
assert.ok(hist.indexOf("Auto optimize") >= 0 && hist.indexOf("Auto optimize") < hist.indexOf("Benchmark"), "the newest run (Auto optimize) comes first");
assert.match(hist, /Recommended/); assert.doesNotMatch(hist, /tbad/);
assert.equal(els.tRec.hidden, false);
assert.match(els.tRecNm.innerHTML, /Apply turns Advanced on, so your other applied settings are used again too/);
const batchRow = els.tMan.innerHTML.split('data-wk="batch"')[1];
assert.match(batchRow, /Preview: 2 MiB · 4 connections from Auto optimize, not applied yet/, "the recommendation is previewed in its row");
assert.match(batchRow, /<option value="2097152" selected>/);
assert.match(batchRow, /saved with another build/);
assert.doesNotMatch(els.tMan.innerHTML.split('data-wk="batch"')[0], /Preview:/);

// 2. Real optimizer payload: a retried run keeps its speed and shows the reason beside it.
render({ ...base, runs: { ...runs, optimize: opt } });
const res = els.tOptRes.innerHTML;
assert.match(res, /125\.0 MB\/s|131\.1 MB\/s/, "the score of the retried setting is shown");
assert.match(res, /MB\/s <span class="why">\(The route changed\.\)<\/span>/, "with its exclusion beside it");
assert.match(res, /<span class="tok">Better<\/span>/);
assert.doesNotMatch(res, /<td>…<\/td>/, "no setting is left without a result");

// 3. Older payloads with `excluded: null` still show speeds.
const old = JSON.parse(JSON.stringify(opt)); old.screen.forEach(r => (r.excluded = null)); old.finalists.forEach(f => (f.excluded = null));
render({ ...base, runs: { ...runs, optimize: old } });
assert.match(els.tOptRes.innerHTML, /100\.0 MB\/s|104\.9 MB\/s/);
console.log("TESTING TAB OK: real Rust payloads, newest first, scores with exclusions, preview before Apply");
