#!/usr/bin/env node
// Build 80 (NX080-05). Run from the repository root with node Scripts/test_report_card80.cjs.
// The Report folder row in Settings > Testing: the real code from app.js with a mock engine and window.
// The card without a folder, with one, with a missing one, and Send report without a folder opening Choose… first.
"use strict";
const fs = require("fs"), vm = require("vm"), assert = require("assert");
const src = fs.readFileSync(process.argv[2] || "Companion/ui/app.js", "utf8").replace(/\r\n/g, "\n");
const a = src.indexOf("const REP_RESULT ="), b = src.indexOf("\n});", src.indexOf('finally { btn.disabled = false; repLoad(); }')) + 4;
assert.ok(a > 0 && b > a, "Report folder code not found in app.js");

const els = {}, handlers = {};
const el = id => els[id] || (els[id] = { id, textContent: "", disabled: false, addEventListener: (_, fn) => { handlers[id] = fn; } });
const engine = { folder: null, present: false, last: null, sends: 0, picks: 0, sendError: null };
const toasts = [];
const ctx = {
  tEl: el, toast: (kind, text) => toasts.push([kind, text]), console, Date,
  fail: (e, what, words) => toasts.push(["error", `${what}: ${words || e.message}`]),
  TAURI: { dialog: {} },
  pickFolder: async () => { engine.picks++; return engine.pickAnswer; },
  api: async (path, opt = {}) => {
    const state = () => ({ folder: engine.folder, present: engine.present, last: engine.last });
    if (path === "/_nx_ui/report") return state();
    if (path === "/_nx_ui/report/folder") { engine.folder = opt.json.path; engine.present = true; return state(); }
    if (path === "/_nx_ui/report/send") {
      engine.sends++;
      if (engine.sendError) { const e = new Error(engine.sendError); e.status = 409; throw e; }
      engine.last = { utc_ms: Date.UTC(2026, 11, 22, 11, 0, 0), from: "pc", result: "saved" };
      return { ok: true, pc_records: 3, iphone_records: 5, pc_only: false };
    }
    throw Error("unexpected " + path);
  },
};
vm.createContext(ctx);
vm.runInContext(src.slice(a, b) + "\nthis.repLoad = repLoad; this.repShow = repShow;", ctx);

const settle = () => new Promise(r => setImmediate(r));
(async () => {
  // Without a folder.
  await ctx.repLoad();
  assert.equal(els.tRepPath.textContent, "Not chosen yet");
  assert.equal(els.tRepLast.textContent, "No report sent yet.");
  // Send report without a folder opens Choose… first; cancelling it sends nothing.
  engine.pickAnswer = null;
  await handlers.tRepSend(); await settle();
  assert.equal(engine.picks, 1); assert.equal(engine.sends, 0); assert.equal(els.tRepSend.disabled, false);
  // Choosing a folder, then sending.
  engine.pickAnswer = "G:\\My Drive\\NewExplorer";
  await handlers.tRepSend(); await settle();
  assert.equal(engine.picks, 2); assert.equal(engine.sends, 1);
  assert.deepEqual(toasts.at(-1), ["ok", "Report saved. Google Drive uploads it when it is running and online."]);
  // With a folder: the path and the last report.
  assert.equal(els.tRepPath.textContent, "G:\\My Drive\\NewExplorer");
  assert.match(els.tRepLast.textContent, /^Last report: .+, from the PC, saved\.$/);
  // With a folder, Send report doesn't ask again.
  await handlers.tRepSend(); await settle();
  assert.equal(engine.picks, 2); assert.equal(engine.sends, 2);
  // With a missing folder (Google Drive not running).
  engine.present = false; engine.sendError = "folder_missing";
  await ctx.repLoad();
  assert.equal(els.tRepPath.textContent, "G:\\My Drive\\NewExplorer (not there now)");
  await handlers.tRepSend(); await settle();
  assert.deepEqual(toasts.at(-1), ["error", "Couldn't send the report: The report folder isn't there. Is Google Drive running?"]);
  engine.last = { utc_ms: 0, from: "iphone", result: "folder_missing" };
  await ctx.repLoad();
  assert.match(els.tRepLast.textContent, /from the iPhone, the folder wasn't there\.$/);
  // Build 80 (R1-03): someone else's LATEST-REPORT.md is in the folder.
  engine.present = true; engine.sendError = "name_taken";
  await handlers.tRepSend(); await settle();
  assert.deepEqual(toasts.at(-1), ["error", "Couldn't send the report: There is already a file named LATEST-REPORT.md in that folder that NewExplorer didn't make. Rename it or choose another folder."]);
  engine.last = { utc_ms: 0, from: "pc", result: "name_taken" };
  await ctx.repLoad();
  assert.match(els.tRepLast.textContent, /from the PC, another file has its name\.$/);
  // In the backup window (no Tauri dialog) the folder is chosen in the Companion window.
  ctx.TAURI = null; engine.folder = null;
  await handlers.tRepPick();
  assert.deepEqual(toasts.at(-1), ["warn", "Choose the report folder in the NewExplorer Companion window."]);
  console.log("REPORT CARD OK: without a folder, with one, with a missing one, Choose… before the first send");
})().catch(e => { console.error(e); process.exitCode = 1; });
