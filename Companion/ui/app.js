/* NewExplorer Companion window. Built from the approved NewExplorer Light design. */
(() => {
"use strict";
const $ = (s, r = document) => r.querySelector(s);
const $$ = (s, r = document) => [...r.querySelectorAll(s)];
const EASE = "cubic-bezier(.22,1,.36,1)", SPRING = "cubic-bezier(.34,1.35,.64,1)";
const H = document.documentElement;
const sleep = ms => new Promise(r => setTimeout(r, ms));

function anim(el, kf, dur, o = {}) {
  if (!el || !el.animate || H.classList.contains("noanim")) return { finished: Promise.resolve(), cancel() {} };
  if (H.classList.contains("rm")) { kf = kf.map(k => { const c = { ...k }; delete c.transform; return c; }); dur = Math.min(dur, 140); }
  return el.animate(kf, { duration: dur, easing: o.easing || EASE, delay: o.delay || 0, fill: o.fill || "none" });
}
const SVG = {
  pause: '<svg width="16" height="16" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true"><rect x="6" y="5" width="4" height="14" rx="1.2"></rect><rect x="14" y="5" width="4" height="14" rx="1.2"></rect></svg>',
  play: '<svg width="16" height="16" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true"><path d="M8 5.5v13a1 1 0 0 0 1.5.86l10.4-6.5a1 1 0 0 0 0-1.72L9.5 4.64A1 1 0 0 0 8 5.5z"></path></svg>',
  x: '<svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" aria-hidden="true"><path d="M6 6l12 12M18 6L6 18"></path></svg>',
  retry: '<svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M20 11a8 8 0 1 0-2.3 5.7"></path><path d="M20 4v7h-7"></path></svg>',
  chk: '<svg class="chk" viewBox="0 0 16 16" aria-hidden="true"><circle cx="8" cy="8" r="8"></circle><path d="M4.6 8.3l2.2 2.2 4.6-4.8"></path></svg>',
  chev: '<svg class="chev" width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M9 6l6 6-6 6"></path></svg>',
  folder: '<svg width="20" height="20" viewBox="0 0 24 24" fill="#007AFF" fill-opacity=".9" aria-hidden="true"><path d="M3 7a2 2 0 0 1 2-2h4l2 2h8a2 2 0 0 1 2 2v8a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z"></path></svg>',
  speaker: '<svg width="16" height="16" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true"><path d="M8 5.5v13a1 1 0 0 0 1.5.86l10.4-6.5a1 1 0 0 0 0-1.72L9.5 4.64A1 1 0 0 0 8 5.5z"></path></svg>'
};


/* ================= PROBLEMS (Build 85) ================= */
// An error on the screen, and one that nobody caught, leaves one line in the engine's log: what the window was doing, the number
// of the answer and the lines of this file. Never a text, a name or a path. At most one a second and 200 a day.
const DOING = {
  "/_nx_ui/pc/list": "open_folder", "/_nx_ui/pc/roots": "open_folder", "/_nx_ui/pc/search": "search", "/_nx_ui/pc/info": "info",
  "/_nx_ui/pc/hash": "checksum", "/_nx_ui/pc/mkdir": "new_folder", "/_nx_ui/pc/rename": "rename", "/_nx_ui/pc/delete": "delete",
  "/_nx_ui/pc/open": "open_file", "/_nx_ui/pc/file": "open_file", "/_nx_ui/pc/write": "copy", "/_nx_ui/pc/compare": "compare",
  "/_nx_ui/pc/duplicates": "duplicates", "/_nx_ui/pc/transfer": "copy", "/_nx_ui/pc/zip": "zip", "/_nx_ui/pc/extract": "unpack",
  "/_nx_ui/pc/archive": "unpack", "/_nx_ui/pc/iso": "unpack", "/_nx_ui/pc/thumb": "thumbnail",
  "/_nx_ui/pc/export-logs": "export_log", "/_nx_ui/pc/open-logs": "export_log", "/_nx_ui/pc/log-path": "export_log",
  "/_nx_ui/pc": "viewer", "/_nx_ui/jobs": "transfer", "/_nx_ui/transfer": "transfer", "/_nx_ui/phone-transfers": "transfer",
  "/_nx_ui/save-from-iphone": "copy", "/_nx_ui/zip-from-iphone": "zip", "/_nx_ui/send-to-iphone": "copy",
  "/_nx_ui/pin": "connect", "/_nx_ui/trust": "trust", "/_nx_ui/trust/details": "device", "/_nx_ui/way": "connect", "/_nx_ui/clipboard": "clipboard", "/_nx_ui/away": "away", "/_nx_ui/config": "settings", "/_nx_ui/ui-settings": "settings",
  "/_nx_ui/report": "send_report", "/_nx_ui/leftovers": "clean_up", "/_nx_ui/open-repo": "open_page", "/_nx_ui/status": "status",
  "/api/iphone/_nx_usb/files/item": "delete", "/api/iphone/_nx_usb/files/upload": "copy", "/api/iphone/_nx_usb/files/download": "open_file",
  "/api/iphone/_nx_usb/files/mkdir": "new_folder", "/api/iphone/_nx_usb/files/rename": "rename", "/api/iphone/_nx_usb/files/search": "search",
  "/api/iphone/_nx_usb/files": "open_folder", "/api/iphone/_nx_usb/photos": "photos", "/api/iphone": "iphone"
};
// The longest beginning of the address that the table knows: whole parts only, so nothing of a name comes along.
function doingOf(path) {
  for (let p = String(path || "").split("?")[0]; p; p = p.slice(0, p.lastIndexOf("/"))) if (DOING[p]) return { doing: DOING[p], place: p.startsWith("/api/iphone") ? "iphone" : p.startsWith("/_nx_ui/pc") ? "pc" : "window" };
  return { doing: "window", place: "window" };
}
const JS_ERRORS = { ApiError: "answer", TypeError: "type_error", RangeError: "range_error", ReferenceError: "reference_error", SyntaxError: "syntax_error", DOMException: "browser" };
const QUIET = new Set(["api", "new ApiError", "ApiError", "problem", "why", "fail", "toast", "phoneFail", "repFail", "linesOf"]);
// The first line of this file in an error's own trail that isn't one of the helpers that every error goes through.
function linesOf(stack) {
  for (const row of String(stack || "").split("\n")) {
    const m = /^\s*at (?:async )?(?:(.+?) \()?\S*\/app\.js[^\s:]*:(\d+):\d+\)?$/.exec(row);
    if (m && !QUIET.has((m[1] || "").replace(/^(?:Object|Array|window)\./, ""))) return +m[2];
  }
  return 0;
}
const PROB = { last: 0, day: 0, n: 0 };
function problem(e, doing, line) {
  if (e && e.name === "AbortError") return;
  const at = e && e.doing || { doing: "window", place: "window" };
  // A PIN or a password that is typed again is no error.
  if (e && e.status === 401 && (at.doing === "connect" || at.doing === "unpack")) return;
  const now = Date.now(), day = Math.floor(now / 864e5);
  if (PROB.day !== day) { PROB.day = day; PROB.n = 0; }
  if (now - PROB.last < 1000 || PROB.n >= 200) return;
  PROB.last = now; PROB.n++;
  sendProblem({
    doing: doing || at.doing, place: at.place, error: e instanceof Error ? JS_ERRORS[e.constructor && e.constructor.name] || "error" : "message",
    status: e && Number.isInteger(e.status) ? e.status : null, src_line: linesOf(e && e.stack) || line || 0, msg_line: linesOf(new Error().stack)
  }, now, 0);
}
// The engine may be the one that is gone: it gets the line when it is back, for a minute.
function sendProblem(row, when, tries) {
  fetch("/_nx_ui/problem", { method: "POST", credentials: "same-origin", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ ...row, late_ms: Date.now() - when }) })
    .catch(() => { if (tries < 12) setTimeout(() => sendProblem(row, when, tries + 1), 5000); });
}
// The words of an error that goes on the screen some other way than fail(): they are the same, and the line is written.
function why(e, doing) { problem(e, doing); return (e && e.message) || String(e); }
addEventListener("error", ev => { if (!/ResizeObserver loop/.test(ev.message || "")) problem(ev.error || ev, "script", ev.lineno); });
addEventListener("unhandledrejection", ev => problem(ev.reason, "script"));

/* ================= ENGINE ================= */
// The window is served by the Companion engine on 127.0.0.1; every call goes back to it with the session cookie.
const TAURI = window.__TAURI__ || null;
let NATIVE = window.__NX_NATIVE__ || { acrylic: false, build: "" };
if (!TAURI) H.classList.add("web");
class ApiError extends Error { constructor(status, msg, path) { super(msg); this.status = status; this.doing = doingOf(path); } }
async function api(path, opt = {}) {
  const init = { method: opt.method || "GET", credentials: "same-origin", headers: {} };
  if (opt.json !== undefined) { init.headers["Content-Type"] = "application/json"; init.body = JSON.stringify(opt.json); }
  else if (opt.body !== undefined) { init.body = opt.body; if (opt.type) init.headers["Content-Type"] = opt.type; }
  if (opt.signal) init.signal = opt.signal;
  if (opt.headers) Object.assign(init.headers, opt.headers);
  if ((path.startsWith("/api/iphone/") || path.startsWith("/_nx_ui/iphone-") || path.startsWith("/_nx_ui/save-from-iphone") || path === "/_nx_ui/zip-from-iphone") && ST?.browse_id)
    init.headers["X-NX-Browse"] = ST.browse_id;
  let r;
  try { r = await fetch(path, init); } catch (e) { if (e.name === "AbortError") throw e; throw new ApiError(0, "The Companion engine isn't answering.", path); }
  if (!r.ok) { let t = ""; try { t = (await r.text()).trim(); } catch (e) {} if (t.startsWith("{")) { try { t = JSON.parse(t).error || t; } catch (e) {} } throw new ApiError(r.status, t || "Something went wrong (" + r.status + ").", path); }
  if (opt.raw) return r;
  const ct = r.headers.get("content-type") || "";
  return ct.includes("json") ? r.json() : r.text();
}
const q = encodeURIComponent;
const phone = p => "/api/iphone" + p;

/* ================= SETTINGS STORE (kept by the engine) ================= */
let UIS = {};
let uisT = 0;
function persist() { clearTimeout(uisT); uisT = setTimeout(() => api("/_nx_ui/ui-settings", { method: "PUT", json: UIS }).catch(() => {}), 250); }

/* ================= SOUND MANAGER ================= */
let AC = null, OUT = null, NB = null;
function ac() {
  if (!AC) {
    const C = window.AudioContext || window.webkitAudioContext; if (!C) return null;
    AC = new C(); const lp = AC.createBiquadFilter(); lp.type = "lowpass"; lp.frequency.value = 9000;
    OUT = AC.createGain(); OUT.connect(lp); lp.connect(AC.destination);
  }
  if (AC.state === "suspended") AC.resume();
  return AC;
}
function env(g, t, a, peak, d) { g.gain.setValueAtTime(0.0001, t); g.gain.exponentialRampToValueAtTime(Math.max(peak, 0.0002), t + a); g.gain.exponentialRampToValueAtTime(0.0001, t + a + d); }
function tone(out, t, { f = 800, f2, type = "sine", a = 0.004, d = 0.12, v = 0.3, det = 0 }) {
  const o = AC.createOscillator(), g = AC.createGain(); o.type = type; o.frequency.setValueAtTime(f, t);
  if (f2) o.frequency.exponentialRampToValueAtTime(f2, t + a + d); o.detune.value = det;
  env(g, t, a, v, d); o.connect(g); g.connect(out); o.start(t); o.stop(t + a + d + 0.05);
}
function noise(out, t, { f = 3000, f2, q = 1, type = "bandpass", a = 0.002, d = 0.05, v = 0.2 }) {
  if (!NB) { NB = AC.createBuffer(1, AC.sampleRate * 0.5, AC.sampleRate); const c = NB.getChannelData(0); for (let i = 0; i < c.length; i++) c[i] = Math.random() * 2 - 1; }
  const s = AC.createBufferSource(); s.buffer = NB; const b = AC.createBiquadFilter(); b.type = type; b.frequency.setValueAtTime(f, t);
  if (f2) b.frequency.exponentialRampToValueAtTime(f2, t + a + d); b.Q.value = q;
  const g = AC.createGain(); env(g, t, a, v, d); s.connect(b); b.connect(g); g.connect(out); s.start(t); s.stop(t + a + d + 0.05);
}
const VOICES = {
  glassTap: ["Glass tap", (o, t) => { tone(o, t, { f: 2400, d: 0.09, v: 0.16 }); tone(o, t, { f: 3610, d: 0.06, v: 0.06 }); noise(o, t, { f: 6500, q: 2, d: 0.012, v: 0.05 }); }],
  softTick: ["Soft tick", (o, t) => { noise(o, t, { f: 4200, q: 3, d: 0.022, v: 0.22 }); tone(o, t, { f: 1900, d: 0.02, v: 0.04 }); }],
  mutedClick: ["Muted click", (o, t) => { noise(o, t, { f: 1500, q: 1.2, d: 0.03, v: 0.28 }); tone(o, t, { f: 230, f2: 150, d: 0.035, v: 0.12 }); }],
  softPop: ["Soft pop", (o, t) => tone(o, t, { f: 480, f2: 900, d: 0.09, v: 0.22 })],
  popDown: ["Pop down", (o, t) => tone(o, t, { f: 860, f2: 430, d: 0.1, v: 0.2 })],
  bubble: ["Bubble", (o, t) => { tone(o, t, { f: 380, f2: 980, d: 0.07, v: 0.18 }); tone(o, t + 0.05, { f: 760, f2: 1300, d: 0.06, v: 0.09 }); }],
  swish: ["Airy swish", (o, t) => noise(o, t, { f: 900, f2: 3400, q: 0.8, a: 0.04, d: 0.15, v: 0.14 })],
  chime: ["Soft chime", (o, t) => { tone(o, t, { f: 1046.5, d: 0.34, v: 0.12 }); tone(o, t + 0.07, { f: 1568, d: 0.42, v: 0.09 }); }],
  bloom: ["Glass bloom", (o, t) => { tone(o, t, { f: 1318.5, a: 0.01, d: 0.5, v: 0.11 }); tone(o, t, { f: 1975.5, a: 0.01, d: 0.42, v: 0.05, det: 5 }); tone(o, t, { f: 2637, d: 0.28, v: 0.025 }); }],
  rise: ["Rise", (o, t) => { tone(o, t, { f: 659, d: 0.12, v: 0.14 }); tone(o, t + 0.07, { f: 988, d: 0.2, v: 0.12 }); }],
  fall: ["Fall", (o, t) => { tone(o, t, { f: 988, d: 0.12, v: 0.13 }); tone(o, t + 0.08, { f: 659, d: 0.22, v: 0.12 }); }],
  thud: ["Low thud", (o, t) => { tone(o, t, { f: 150, f2: 70, d: 0.14, v: 0.32 }); noise(o, t, { type: "lowpass", f: 700, d: 0.05, v: 0.1 }); }],
  knock: ["Soft knock", (o, t) => { [0, 0.09].forEach(k => { tone(o, t + k, { f: 310, f2: 180, d: 0.06, v: 0.22 }); noise(o, t + k, { f: 1200, q: 2, d: 0.02, v: 0.08 }); }); }],
  buzz: ["Muted buzz", (o, t) => { tone(o, t, { type: "triangle", f: 180, d: 0.17, v: 0.1 }); tone(o, t, { type: "triangle", f: 187, d: 0.17, v: 0.08 }); }],
  alert: ["Gentle alert", (o, t) => { tone(o, t, { f: 880, d: 0.13, v: 0.12 }); tone(o, t + 0.12, { f: 740, d: 0.2, v: 0.11 }); }],
  confirm: ["Confirm", (o, t) => { tone(o, t, { f: 784, d: 0.08, v: 0.12 }); tone(o, t + 0.06, { f: 1175, d: 0.17, v: 0.11 }); }],
  doubleTap: ["Double tap", (o, t) => { VOICES.glassTap[1](o, t); VOICES.glassTap[1](o, t + 0.075); }]
};
const GROUPS = [["dev", "Device connections"], ["tr", "Transfers"], ["file", "File operations"], ["ui", "Interface interactions"], ["sys", "System feedback"]];
const EV = {};
[
  ["dev", "connected", "iPhone connected", 1, "bloom chime rise"],
  ["dev", "disconnected", "iPhone disconnected", 1, "fall popDown thud"],
  ["dev", "wifi", "Wi-Fi connection established", 1, "rise bubble glassTap"],
  ["dev", "usb", "USB connection established", 1, "knock mutedClick rise"],
  ["dev", "method", "Connection method changed", 1, "swish doubleTap softPop"],
  ["dev", "lost", "Connection lost", 1, "buzz fall alert"],
  ["tr", "tStart", "Transfer started", 0, "swish softPop softTick"],
  ["tr", "tDone", "Transfer completed", 1, "chime confirm bloom"],
  ["tr", "tPause", "Transfer paused", 0, "softTick mutedClick popDown"],
  ["tr", "tResume", "Transfer resumed", 0, "softPop softTick bubble"],
  ["tr", "tCancel", "Transfer cancelled", 1, "popDown fall knock"],
  ["tr", "tFail", "Transfer failed", 1, "buzz thud alert"],
  ["tr", "tAll", "All queued transfers completed", 1, "bloom chime rise"],
  ["file", "fCopy", "File copied", 1, "softPop glassTap bubble"],
  ["file", "fMove", "File moved", 1, "swish softPop doubleTap"],
  ["file", "fDelete", "File deleted", 1, "popDown swish thud"],
  ["file", "fRename", "File renamed", 0, "softTick glassTap mutedClick"],
  ["file", "fFolder", "Folder created", 0, "bubble softPop glassTap"],
  ["file", "fDone", "Operation completed", 1, "confirm chime bloom"],
  ["file", "fCancel", "Operation cancelled", 1, "popDown knock fall"],
  ["file", "fFail", "Operation failed", 1, "thud buzz alert"],
  ["ui", "swOn", "Switch enabled", 1, "softTick glassTap softPop"],
  ["ui", "swOff", "Switch disabled", 1, "mutedClick softTick popDown"],
  ["ui", "btn", "Button pressed", 0, "mutedClick softTick glassTap"],
  ["ui", "nav", "Navigation section changed", 0, "softTick swish glassTap"],
  ["ui", "tabOpen", "Tab opened", 0, "softPop bubble softTick"],
  ["ui", "tabClose", "Tab closed", 0, "popDown mutedClick softTick"],
  ["ui", "tabSwitch", "Tab switched", 0, "softTick glassTap mutedClick"],
  ["ui", "pane", "Pane layout changed", 0, "swish softPop softTick"],
  ["ui", "sel", "Selection changed", 0, "softTick glassTap mutedClick"],
  ["sys", "saved", "Settings saved", 0, "glassTap confirm softTick"],
  ["sys", "warn", "Warning", 1, "alert knock buzz"],
  ["sys", "error", "Error", 1, "buzz thud alert"],
  ["sys", "confirm", "Confirmation", 1, "confirm chime softPop"]
].forEach(([g, id, name, on, v]) => { EV[id] = { g, id, name, on: !!on, voices: v.split(" ") }; });



function defSound() { const ev = {}; for (const id in EV) ev[id] = { on: EV[id].on, v: 0.8, voice: 0 }; return { master: true, vol: 0.5, ev }; }
function loadSound(s) { const d = defSound(); if (!s || !s.ev) return d; for (const id in d.ev) if (s.ev[id]) d.ev[id] = { ...d.ev[id], ...s.ev[id] }; d.master = s.master !== false; d.vol = typeof s.vol === "number" ? s.vol : d.vol; return d; }
let S = defSound();

function playNow(id, preview) {
  if (!ac()) return; const e = EV[id], cfg = S.ev[id]; const g = AC.createGain();
  g.gain.value = Math.pow(S.vol, 1.6) * cfg.v * 1.6; g.connect(OUT);
  VOICES[e.voices[cfg.voice] || e.voices[0]][1](g, AC.currentTime + 0.005);
  setTimeout(() => g.disconnect(), 1500);
}
const lastAt = {}; let queue = [], qt = 0, lastUi = 0;
function sfx(...ids) {
  if (!S.master) return;
  const id = ids.find(i => EV[i] && S.ev[i].on); if (!id) return;
  const now = performance.now(); if (lastAt[id] && now - lastAt[id] < 180) return; // duplicate-event suppression
  lastAt[id] = now; ac(); queue.push(id); if (!qt) qt = setTimeout(flush, 30);
}
function flush() {
  qt = 0; let q = queue; queue = [];
  const important = q.filter(i => EV[i].g !== "ui"); if (important.length) q = important; // a real event wins over the click that caused it
  const id = q[0]; if (!id) return;
  if (EV[id].g === "ui") { const n = performance.now(); if (n - lastUi < 70) return; lastUi = n; }
  playNow(id);
}
document.addEventListener("pointerdown", () => { if (AC && AC.state === "suspended") AC.resume(); }, true);


/* ================= APPEARANCE ================= */
const DEF_A = { transp: true, glass: 1, tint: 0.56, anim: true, reduce: false, click1: false, compact: false };
let A = { ...DEF_A };
const sysReduce = matchMedia("(prefers-reduced-motion: reduce)");
function applyA() {
  // Solid light window when the user turns transparency off, or Windows can't draw acrylic (turned off in Windows, Windows 10).
  H.classList.toggle("opaque", !A.transp || !NATIVE.acrylic);
  H.style.setProperty("--g", A.glass); H.style.setProperty("--tint", A.tint);
  H.classList.toggle("noanim", !A.anim);
  H.classList.toggle("rm", A.anim && (A.reduce || sysReduce.matches));
  applyLayout();
}
/* Build 70: Normal or Compact. Compact has a side bar of icons, the page title in the window bar with the page's
   tools beside it, and one-line file rows with columns. The button beside the window buttons and Settings >
   Appearance > Layout both switch it. */
function applyLayout() {
  const on = !!A.compact;
  H.classList.toggle("compact", on);
  document.querySelectorAll("#lay [data-lay]").forEach(b => b.setAttribute("aria-pressed", String((b.dataset.lay === "1") === on)));
  const r = document.getElementById(on ? "aLayC" : "aLayN"); if (r) r.checked = true;
  // The page title row takes the window bar's place, so it is where the window is dragged from.
  document.querySelectorAll(".pg>main>.rise:first-child").forEach(h => h.setAttribute("data-tauri-drag-region", ""));
  // Photos and iPhone Files: their tools sit beside the title in Compact, under it in Normal.
  for (const id of ["phTools", "fiTools"]) {
    const t = document.getElementById(id); if (!t) continue;
    const head = t.closest("main") && t.closest("main").firstElementChild; if (!head || head === t) continue;
    if (on && t.parentElement !== head) head.appendChild(t);
    else if (!on && t.parentElement === head) head.after(t);
  }
  if (applyLayout.nav) requestAnimationFrame(applyLayout.nav); // set once the side bar is ready (below)
}
applyA();
let saveT = 0;
function saved() { UIS.sound = S; UIS.appear = A; persist(); clearTimeout(saveT); saveT = setTimeout(() => sfx("saved"), 600); }
// The app calls this when Windows turns transparency on or off.
window.nxNative = n => { NATIVE = { ...NATIVE, ...(n || {}) }; applyA(); if (typeof appearUI === "function") appearUI(); };

/* ================= REFS ================= */
const ws = $(".workspace");
const aside = $("aside", ws), navind = $("#navind");
const pages = {}; $$(".pg", ws).forEach(p => pages[p.dataset.pg] = p);
const ORDER = ["home", "devices", "thispc", "photos", "files", "settings"];
let cur = "home";

/* ================= WINDOW (the native Windows frame: snap, resize, shadow, 8px corners) ================= */
(() => {
  const cMax = $("#cMax", ws);
  const MAXI = '<svg width="10" height="10" viewBox="0 0 10 10"><rect x=".5" y=".5" width="9" height="9" rx="1.5" fill="none" stroke="currentColor" stroke-width="1"/></svg>';
  const REST = '<svg width="10" height="10" viewBox="0 0 10 10"><rect x=".5" y="2.5" width="7" height="7" rx="1.5" fill="none" stroke="currentColor" stroke-width="1"/><path d="M2.5 2.5V2a1.5 1.5 0 0 1 1.5-1.5h4A1.5 1.5 0 0 1 9.5 2v4A1.5 1.5 0 0 1 8 7.5h-.5" fill="none" stroke="currentColor" stroke-width="1"/></svg>';
  if (!TAURI) return;
  const w = TAURI.window.getCurrentWindow();
  $("#cMin", ws).onclick = () => w.minimize();
  cMax.onclick = () => w.toggleMaximize();
  $("#cClose", ws).onclick = () => w.close();
  const sync = async () => { try { const m = await w.isMaximized(); cMax.innerHTML = m ? REST : MAXI; cMax.setAttribute("aria-label", m ? "Restore" : "Maximize"); } catch (e) {} };
  w.onResized(sync); sync();
})();
addEventListener("resize", () => requestAnimationFrame(() => { layoutPanes(false); placeNav(false); placeTabInd(false); }));


/* ================= TOAST & DIALOG ================= */
const toastEl = $("#toast", ws); let toastT = 0;
// A red message comes only from fail(), so that each one leaves its line in the log.
// act: a button in it, { label, run }. Then it stays longer.
function toast(kind, text, act) {
  const c = { warn: ["#ff9f0a", "!"], error: ["#ff3b30", "×"], ok: ["#34c759", "✓"] }[kind];
  const i = toastEl.querySelector("i"); i.style.background = c[0]; i.textContent = c[1]; toastEl.querySelector("span").textContent = text;
  const b = toastEl.querySelector("button"); b.hidden = !act; b.textContent = act ? act.label : ""; b.onclick = act ? () => { toastEl.classList.remove("on"); act.run(); } : null;
  toastEl.classList.add("on"); clearTimeout(toastT); toastT = setTimeout(() => toastEl.classList.remove("on"), act ? 8000 : 2600);
}
// Build 84: a line that stays as long as the work takes. Returns the function that ends it.
function toastWhile(text) {
  let shown = false;
  const start = setTimeout(() => { shown = true; toast("warn", text); clearTimeout(toastT); }, 300);
  return () => { clearTimeout(start); if (shown && toastEl.querySelector("span").textContent === text) toastEl.classList.remove("on"); };
}
const scrim = $("#scrim", ws);
const dlgNo = $("#dlgNo", ws), NO_LABEL = dlgNo.textContent;
let dlgHide;
// no: the second button's words, or null for a single-button notice. careful: for a question that can follow another one at once. Enter means No, and the second click of a double click counts for nothing.
function confirmDlg(title, text, yes, no, careful) {
  return new Promise(res => {
    clearTimeout(dlgHide); // Build 84: the end of the question before this one must not hide it.
    $("#dlgT", ws).textContent = title; $("#dlgP", ws).textContent = text; $("#dlgP", ws).style.whiteSpace = "pre-line"; $("#dlgYes", ws).textContent = yes;
    dlgNo.hidden = no === null; dlgNo.textContent = no || NO_LABEL;
    scrim.hidden = false; requestAnimationFrame(() => scrim.classList.add("on")); (careful ? dlgNo : $("#dlgYes", ws)).focus();
    const done = v => { scrim.classList.remove("on"); dlgHide = setTimeout(() => scrim.hidden = true, 220); $("#dlgYes", ws).onclick = $("#dlgNo", ws).onclick = null; document.removeEventListener("keydown", k); res(v); };
    const k = e => { if (e.key === "Escape") done(false); };
    $("#dlgYes", ws).onclick = e => { if (!careful || e.detail < 2) done(true); }; $("#dlgNo", ws).onclick = () => done(false); document.addEventListener("keydown", k);
  });
}

// words: what the screen says instead of the error's own words.
function fail(e, what, words) { if (e && e.name === "AbortError") return; const m = words || why(e); if (words) problem(e); toast("error", what ? `${what}: ${m}` : m); sfx("error"); }

/* ================= SIDEBAR & SECTIONS ================= */
const navs = $$(".nav", aside); navs.forEach((a, i) => { a.dataset.nav = ORDER[i]; a.setAttribute("href", "#"); });
function placeNav(animate = true) {
  const a = navs.find(n => n.dataset.nav === cur); if (!a) return;
  if (!animate) navind.style.transition = "none";
  navind.style.transform = `translateY(${a.offsetTop}px)`;
  if (!animate) { navind.offsetWidth; navind.style.transition = ""; }
}
applyLayout.nav = () => placeNav(false);
/* Build 87: Photos and iPhone Files stand at the left only while a phone is there. The page that is open keeps its entry. */
function navShow() {
  const there = !!conn && conn !== "off" || DV.devs.some(dvHere);
  navs.forEach(n => { if (n.dataset.nav === "photos" || n.dataset.nav === "files") n.hidden = !there && n.dataset.nav !== cur; });
}
const firstShow = {}, onShow = {};
function go(name, quiet) {
  if (name === cur || !pages[name]) return;
  if (listingRetry?.page === "photos" && PH.items.length) PH.more = true;
  clearListingRetry();
  const a = pages[cur], b = pages[name], dir = ORDER.indexOf(name) > ORDER.indexOf(cur) ? 1 : -1; const was = cur; cur = name;
  navs.forEach(n => { n.classList.toggle("navon", n.dataset.nav === name); n.toggleAttribute("aria-current", n.dataset.nav === name); });
  navShow(); placeNav(true); if (!quiet) sfx("nav");
  b.classList.add("cur"); b.style.zIndex = 2; a.style.zIndex = 1;
  anim(b, [{ opacity: 0, transform: `translateY(${10 * dir}px)` }, { opacity: 1, transform: "none" }], 280);
  const out = anim(a, [{ opacity: 1 }, { opacity: 0, transform: `translateY(${-6 * dir}px)` }], 190, { fill: "forwards" });
  out.finished.then(() => { if (cur !== was) a.classList.remove("cur"); out.cancel && out.cancel(); });
  if (was === "photos" && typeof stopPhotoLoads === "function") stopPhotoLoads();
  if (name === "photos" && firstShow.photos && typeof resumePhotoLoads === "function") resumePhotoLoads();
  const first = !firstShow[name]; firstShow[name] = 1;
  onShow[name] && onShow[name](first);
  if (name === "thispc") requestAnimationFrame(() => { layoutPanes(false); placeTabInd(false); });
}
navs.forEach(n => n.addEventListener("click", e => { e.preventDefault(); go(n.dataset.nav); }));
$$("a[href]", ws).forEach(a => { if (!a.dataset.nav) a.addEventListener("click", e => e.preventDefault()); });
pages.home.classList.add("cur"); firstShow.home = 1;
// Links and pictures never start a browser drag or open as a page.
ws.addEventListener("dragstart", e => { if (e.target.closest && e.target.closest("a,img")) e.preventDefault(); });
document.addEventListener("contextmenu", e => { if (!e.target.closest("input,textarea")) e.preventDefault(); });

/* ================= GENERIC FEEDBACK SOUNDS ================= */
ws.addEventListener("change", e => { const t = e.target; if (t.matches(".sw input")) { sfx(t.checked ? "swOn" : "swOff"); } });
ws.addEventListener("click", e => { if (e.target.closest(".btn, .ib")) sfx("btn"); });


/* ================= CONNECTION ================= */
const homeMain = pages.home;
const devCard = $("#devCard", homeMain);
// Build 76 (NX076-08): the status chip carries the same 24-unit line symbol as the iPhone, before its words.
// The words live in their own span, so swapText changes them without removing the symbol.
const CONN_SVG = (inner, extra = "") => `<svg class="cicon" width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.95" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true" focusable="false"${extra}>${inner}</svg>`;
const CONN_ICON = {
  wifi: CONN_SVG('<path d="M2 8a15.3 15.3 0 0 1 20 0M5.55 11.84a9.95 9.95 0 0 1 12.9 0M9 15.62a4.65 4.65 0 0 1 6 0" stroke-width="2.35"/><circle cx="12" cy="19.3" r="1.68" fill="currentColor" stroke="none"/>'),
  usb: CONN_SVG('<path d="M12 19V5m0 12-5.2-3.6a2.5 2.5 0 0 1-1.2-2.2V9.6M12 13.4l5.2-3.3a2.4 2.4 0 0 0 1.2-2.2V7"/><g fill="currentColor" stroke="none"><circle cx="12" cy="19.9" r="2.65"/><circle cx="5.6" cy="8.4" r="2.25"/><rect x="16.25" y="3.7" width="4.3" height="4.3" rx=".65"/><path d="M11.54 1.3q.46-.8.92 0l2.89 4.57q.3.58-.35.58H9q-.66 0-.35-.58Z"/></g>'),
  off: CONN_SVG('<g transform="rotate(-45 12 12)"><path d="M9.8 8.6H6.1a3.4 3.4 0 0 0 0 6.8h3.7m4.4-6.8h3.7a3.4 3.4 0 0 1 0 6.8h-3.7M12 4.2v2M12 17.8v2"/></g>'),
  warn: CONN_SVG('<path d="M20.9 9A9.2 9.2 0 0 0 4 7m17-3v5h-5M3.1 15A9.2 9.2 0 0 0 20 17M3 20v-5h5"/>'),
  lock: CONN_SVG('<rect x="4.8" y="10" width="14.4" height="11" rx="2.8"/><path d="M7.6 10V7a4.4 4.4 0 1 1 8.8 0v3m-4.4 4v3"/>'),
  share: CONN_SVG('<path d="M2.3 9V5.4a2 2 0 0 1 2-2h4.2L11.2 6h8.4a2 2 0 0 1 2 2v3m-19.3-2v9a2 2 0 0 0 2 2h7M14 17h8m-3.5-3.5L22 17l-3.5 3.5"/>'),
};
const chip = $("#devChip", devCard); chip.classList.add("cchip");
const chipIcon = document.createElement("span"); chipIcon.className = "cic"; chipIcon.innerHTML = CONN_ICON.wifi;
const chipTxt = document.createElement("span"); chipTxt.className = "swap"; chipTxt.textContent = chip.textContent.trim();
chip.replaceChildren(chipIcon, chipTxt);
const pill = $("#pill", aside); const pillTxt = (() => { const t = [...pill.childNodes].find(n => n.nodeType === 3 && n.textContent.trim()); const s = document.createElement("span"); s.className = "swap"; s.textContent = t.textContent.trim(); t.replaceWith(s); return s; })();
// Build 70: Compact shows only the dot, so the words show on hover.
const pillTitle = () => { pill.title = pillTxt.textContent.trim(); };
pillTitle(); new MutationObserver(pillTitle).observe(pillTxt, { childList: true, characterData: true, subtree: true });
// While something transfers, the pill shows it (name, %, time left and a thin bar); a click opens Home (build 56).
let pillConn = pillTxt.textContent, pillBusy = false;
const pillStat = document.createElement("span"); pillStat.className = "pstat"; pillStat.hidden = true; pill.appendChild(pillStat);
const pillBar = document.createElement("i"); pillBar.className = "pbar"; pill.appendChild(pillBar);
pill.addEventListener("click", () => { if (pillBusy) go("home"); });
function pillTransfer(t) {
  const on = !!t;
  if (on !== pillBusy) { pillBusy = on; pill.classList.toggle("pill-tr", on); pillStat.hidden = !on; pill.title = on ? "Show transfers on Home" : ""; if (!on) { pillTxt.textContent = pillConn; pillBar.style.width = "0%"; } }
  if (!on) return;
  pillTxt.textContent = t.name || "Transferring";
  const pct = Math.floor(pctOf(t)), parts = [];
  if (t.state === "paused") parts.push("Paused"); else if (t.state === "conflict") parts.push("Waiting");
  else { if (t.total > 0) parts.push(pct + "%"); if (t.speed > 0 && t.total > t.bytes) { const s = Math.round((t.total - t.bytes) / t.speed); parts.push(s < 60 ? `${Math.max(1, s)} s` : `${Math.round(s / 60)} min`); } }
  pillStat.textContent = parts.join(" · ");
  pillBar.style.width = (t.total > 0 ? pct : 0) + "%";
}
const devNote = $("#devNote"), DEV_NOTE = devNote.textContent, devPic = $("#devPic");
const pinRow = $("#pinRow"), pinIn = $("#pinIn"), pinMsg = $("#pinMsg"), PIN_MSG = pinMsg.textContent;
let conn = null, shown = null, ST = null, lostT = 0, everConnected = false;
function swapText(el, txt) {
  if (!el) return;
  clearTimeout(el.swapTimer);
  if (el.textContent === txt) { el.classList.remove("out"); return; }
  el.classList.add("out");
  el.swapTimer = setTimeout(() => { el.textContent = txt; el.classList.remove("out"); }, 160);
}
const CONN_T = { wifi: ["Connected · Wi-Fi", "Connected over Wi-Fi"], usb: ["Connected · USB", "Connected over USB"], off: ["Not connected", "Not connected"], warn: ["Reconnecting…", "Reconnecting…"], lock: ["Waiting for PIN", "Enter the PIN"], share: ["Using shared folder · Wi-Fi", "Using shared folder · Wi-Fi"] };
// Build 57: the iPhone is using this PC's shared folder over Wi-Fi, but it hasn't connected so the
// PC can browse it (this PC isn't trusted on the iPhone, or the link isn't up). Photos and iPhone Files stay locked.
const SHARE_NOTE = "To see its photos and files here, choose Trust this PC in NewExplorer on the iPhone.";
const WIFI_SHUT = "Windows has this network as Private, and its firewall lets NewExplorer Companion in only in Public ones. So a phone finds this PC here but can't connect over Wi-Fi. In Windows Security, open Firewall & network protection, then Allow an app through firewall, and tick Private for newexplorer-companion.";
const offLike = s => s === "off" || s === "share";
const sharing = st => !!(st && st.wifi_visitors && st.wifi_visitors.length);
function visibleConnection() {
  return phoneLinked() && !phoneOk() ? "warn" : conn || "off";
}
function setConn(state, sound) {
  const was = conn; conn = state; clearTimeout(lostT); lostT = 0;
  if (state !== "wifi" && state !== "usb") clearListingRetry();
  displayConn(visibleConnection(), was);
  if (sound) sfx(...sound);
  phoneStateChanged(was, state);
}
function displayConn(state, was) {
  const T = CONN_T[state];
  swapText(chipTxt, T[0]); if (chip.dataset.icon !== state) { chip.dataset.icon = state; chipIcon.innerHTML = CONN_ICON[state]; } pillConn = T[1]; if (!pillBusy) swapText(pillTxt, T[1]); const dm = $("#drives .drive.iphone .meta"); if (dm) swapText(dm, T[1]);
  const warn = state === "warn" || state === "lock";
  chip.classList.toggle("chip-off", offLike(state)); chip.classList.toggle("chip-warn", warn);
  pill.classList.toggle("pill-off", offLike(state)); pill.classList.toggle("pill-warn", warn);
  ws.classList.toggle("conn-off", offLike(state)); ws.classList.toggle("conn-warn", warn);
  shown = state;
  devNote.textContent = state === "share" ? SHARE_NOTE : state === "lock" ? "Choose Trust this PC on the iPhone and no PIN is needed." : state === "warn" ? "The iPhone stopped answering. Waiting for it to come back." : DEV_NOTE;
  setTimeout(homeAgain); // Build 85: the details of the phone in use, once this page is ready
  const showPin = state === "lock";
  if (showPin && pinRow.hidden) { pinRow.hidden = false; anim(pinRow, [{ opacity: 0, transform: "translateY(-6px)" }, { opacity: 1, transform: "none" }], 260); }
  if (!showPin) pinRow.hidden = true;
  if ((state === "wifi" || state === "usb") && was !== state) { devPic.classList.remove("bounce"); devPic.offsetWidth; devPic.classList.add("bounce"); }
}
// A phone that came in with the PIN has no page, so the way to end it stands in its row on Home.
async function pinEnd() {
  if (conn !== "wifi" && conn !== "usb") return;
  try { await api("/_nx_ui/pin", { method: "DELETE" }); ST.pin_set = false; setConn("lock", ["disconnected"]); } catch (e) { fail(e, "Couldn't disconnect"); }
}
let checkingPin = false;
async function unlock(input, msgEl) {
  const pin = input.value.replace(/\s+/g, "");
  if (!pin) { input.focus(); return; }
  if (checkingPin) return;
  // The engine gives up after about 15 seconds; this only covers an engine that stops answering.
  checkingPin = true; if (msgEl) msgEl.textContent = "Checking the PIN…";
  const stop = new AbortController(), timer = setTimeout(() => stop.abort(), 35000);
  try {
    try { await api("/_nx_ui/pin", { method: "POST", json: { pin }, signal: stop.signal }); }
    catch (e) { if (e.name === "AbortError") throw new ApiError(0, "The iPhone didn't answer. Open NewExplorer on the iPhone, keep it on screen, and try again."); throw e; }
    input.value = ""; if (msgEl) msgEl.textContent = PIN_MSG;
    // A successful unlock changes the binding. Never start a listing with the old one.
    deniedBrowse = null; await pollStatus();
  } catch (e) {
    const t = e.status === 401 ? "That PIN didn't work. Check the PIN in NewExplorer on your iPhone." : msgEl ? why(e) : e.message;
    if (msgEl) { msgEl.textContent = t; sfx("error"); } else fail(e, "", t);
    anim(input, [{ transform: "translateX(-5px)" }, { transform: "translateX(5px)" }, { transform: "translateX(-3px)" }, { transform: "none" }], 300); input.select();
  } finally { clearTimeout(timer); checkingPin = false; }
}
$("#pinGo").onclick = () => unlock(pinIn, pinMsg);
pinIn.addEventListener("keydown", e => { if (e.key === "Enter") unlock(pinIn, pinMsg); });
// Lock panels on Photos and iPhone Files
$$("[data-lock]").forEach(l => { const inp = $("input", l), b = $("button", l); b.onclick = () => unlock(inp, $("[data-lock-p]", l)); inp.addEventListener("keydown", e => { if (e.key === "Enter") unlock(inp, $("[data-lock-p]", l)); }); });
function lockPanels() {
  const ok = phoneOk();
  const reconnecting = visibleConnection() === "warn";
  $$("[data-lock]").forEach(l => {
    l.hidden = ok;
    $("[data-lock-pin]", l).hidden = conn !== "lock";
    $("[data-lock-t]", l).textContent = reconnecting ? "Reconnecting…" : conn === "lock" ? "Enter the PIN from your iPhone" : "Connect your iPhone";
    $("[data-lock-p]", l).textContent = conn === "lock" ? "NewExplorer on your iPhone shows the PIN. Choose Trust this PC there and no PIN is needed." : reconnecting ? "The iPhone stopped answering. Waiting for it to come back." : conn === "share" ? SHARE_NOTE : "Open NewExplorer on your iPhone and connect it by cable or over Wi-Fi.";
  });
  $("#phTools").classList.toggle("dis", !ok); $("#fiTools").classList.toggle("dis", !ok);
  $("#phScroll").hidden = !ok; $("[data-files]").hidden = !ok;
}
function phoneStateChanged(was, now) {
  lockPanels();
  const ok = s => s === "wifi" || s === "usb";
  if (ok(was) && !ok(now)) resetPhone();
  if (ok(now) && !ok(was)) { phoneReady(); }
}
function linkOf(st) { return st.link === "usb" ? "usb" : "wifi"; }
let statusSeq = 0, resumeRead = false, deniedBrowse = null;
let verifyAfter = 0, verifyDelay = 1500;
let needsReadiness = false, pausedNavigation = null;

// Keep only navigation hints in memory during an identity gap. The opaque browse_id
// binds the phone, credential, unlock generation, PC root and phone server epoch.
function changeBrowseSession(prev, st) {
  if (prev?.browse_id && !pausedNavigation) {
    pausedNavigation = !st.browse_id && prev.pin_set && prev.browse_id !== deniedBrowse ? {
      id: prev.browse_id, serial: prev.device_serial, share: prev.shared_root,
      folder: FI.resumeFolder || FI.lastFolder, album: UIS.photos?.album
    } : null;
  }
  // Never use persisted, unbound settings to navigate a newly opened dashboard.
  delete UIS.files; delete UIS.photos;
  FI.lastFolder = FI.resumeFolder = null;
  phAlbum.replaceChildren(); fiRoot.replaceChildren(); fiCrumbs.replaceChildren();
  phSearch.value = ""; fiSearch.value = "";
  resetPhone();
}
function resumeNavigation(st, roots) {
  const saved = pausedNavigation;
  pausedNavigation = null;
  if (!saved || !st.pin_set || saved.id !== st.browse_id ||
      saved.serial !== st.device_serial || saved.share !== st.shared_root) return;
  const folder = saved.folder;
  if (folder && roots.some(r => !r.is_photos && r.id === folder.root) &&
      (folder.path === "/" || folder.scope)) FI.resumeFolder = folder;
  if (saved.album && roots.some(r => r.is_photos && r.id === "photos"))
    UIS.photos = { album: saved.album }; // loadAlbums checks the fresh album list.
}
async function pollStatus() {
  const seq = ++statusSeq;
  let st;
  // Build 87: while somebody has this window in front, a new text needs no notice of Windows.
  const front = !document.hidden && document.hasFocus?.() ? { "X-NX-Front": "1" } : undefined;
  try { st = await api("/_nx_ui/status", { signal: AbortSignal.timeout(6000), headers: front }); }
  catch (e) {
    if (seq === statusSeq && phoneLinked()) setConn("warn");
    return;
  }
  if (seq !== statusSeq) return;
  const first = !ST; const prev = ST; ST = st; awDraw();
  // Somebody has clicked the notice of Windows.
  if (st.show_texts) txOpen();
  const changed = prev && (prev.browse_id !== st.browse_id || prev.device_serial !== st.device_serial || prev.shared_root !== st.shared_root);
  // The engine may still report the same rejected PIN until it is replaced.
  if (changed && st.browse_id && st.browse_id !== deniedBrowse) deniedBrowse = null;
  if (deniedBrowse && st.browse_id === deniedBrowse) st.pin_set = false;
  const resume = resumeRead; resumeRead = false;
  if (first || changed) changeBrowseSession(prev, st);
  const saved = pausedNavigation;
  if (saved && ((st.browse_id && (st.browse_id !== saved.id || !st.pin_set)) ||
      (st.device_serial && st.device_serial !== saved.serial) ||
      (st.shared_root != null && st.shared_root !== saved.share))) pausedNavigation = null;
  const present = st.usb_state === "connected";
  if (first || prev.lan_enabled !== st.lan_enabled) swLan.checked = !!st.lan_enabled;
  if (first || prev.autostart !== st.autostart) swAuto.checked = !!st.autostart;
  if (first || prev.allow_shared_webdav !== st.allow_shared_webdav) swShared.checked = !!st.allow_shared_webdav;
  if (first || prev.shared_root !== st.shared_root || prev.lan_url !== st.lan_url || prev.lan_enabled !== st.lan_enabled) connInfo();
  // Build 85: the iPhone finds this PC and doesn't get in.
  $$("[data-shut]").forEach(n => { n.hidden = !(st.wifi_shut && st.lan_enabled); n.textContent = n.hidden ? "" : WIFI_SHUT; });
  if (first && !present) { setConn(sharing(st) ? "share" : "off"); return; }
  if (present) {
    clearTimeout(lostT); lostT = 0;
    everConnected = true;
    // The watcher keeps routing information during short drops for live jobs.
    // Presence, cached capabilities and a saved credential alone cannot unlock the UI.
    if (changed || resume) { verifyAfter = 0; verifyDelay = 1500; }
    if (st.browse_reachable === false || (st.pin_set && !st.browse_id)) {
      if ((!listingRetry || !st.pin_set) && conn !== "warn") setConn("warn");
      return;
    }
    const want = !st.pin_set ? "lock" : linkOf(st);
    if (want !== "lock" && !listingRetry &&
        (needsReadiness || first || changed || resume || !phoneLinked() || prev.link !== st.link)) {
      if (conn !== "warn") setConn("warn");
      if (document.hidden || Date.now() < verifyAfter) return;
      try {
        const r = await listingRead("/_nx_usb/roots", undefined, 8000);
        if (seq !== statusSeq) return;
        if (!Array.isArray(r.roots)) throw new ApiError(0, "Incomplete folder list.");
        resumeNavigation(st, r.roots);
        needsReadiness = false;
        verifyAfter = 0; verifyDelay = 1500;
      } catch (e) {
        if (seq !== statusSeq) return;
        if (e.status === 401 || e.status === 403) { pausedNavigation = null; deniedBrowse = st.browse_id; setConn("lock"); }
        else { verifyAfter = Date.now() + verifyDelay; verifyDelay = Math.min(12000, verifyDelay * 2); }
        return;
      }
    }
    if (want === conn) {
      if (!changed && !resume && st.pin_set && listingRetry && Date.now() >= listingRetry.due) retryListing();
      return;
    }
    if (offLike(conn) || conn === "warn") setConn(want, want === "lock" ? ["connected"] : ["connected", want]);
    else if (want === "lock") setConn("lock");
    else if (conn === "lock") setConn(want, ["connected", want]);
    else setConn(want, ["method", want]);
  } else if (offLike(conn)) {
    const want = sharing(st) ? "share" : "off";
    if (want !== conn) setConn(want);
  } else if (!lostT) {
    // a short drop is shown as Reconnecting; after a while it counts as disconnected
    setConn("warn", ["lost"]);
    lostT = setTimeout(() => { if (conn === "warn") setConn(sharing(ST) ? "share" : "off", ["disconnected"]); }, 8000);
  }
}
const swLan = $("#swLan"), swAuto = $("#swAuto"), swShared = $("#swShared");
async function setCfg(sw, key) {
  try { await api("/_nx_ui/config", { method: "POST", json: { [key]: sw.checked } }); if (ST) ST[key] = sw.checked; }
  catch (e) { sw.checked = !sw.checked; fail(e, "Couldn't change that setting"); }
}
swLan.addEventListener("change", () => setCfg(swLan, "lan_enabled"));
swAuto.addEventListener("change", () => setCfg(swAuto, "autostart"));
// Build 76 review (B76-03): off by default; on lets other WebDAV apps use the Wi-Fi password.
swShared.addEventListener("change", () => setCfg(swShared, "allow_shared_webdav"));


/* ================= FORMATTING ================= */
function fmtSize(n) { n = +n || 0; if (n < 1024) return n + (n === 1 ? " byte" : " bytes"); const u = ["KB", "MB", "GB", "TB"]; let i = -1; do { n /= 1024; i++; } while (n >= 1024 && i < u.length - 1); return (n >= 100 || i === 0 ? Math.round(n) : n.toFixed(1)) + " " + u[i]; }
function fmtSpeed(b) { return b > 0 ? (b / 1000000).toFixed(2) + " MB/s" : ""; }
function fmtDate(sec) {
  if (!sec) return ""; const d = new Date(sec * 1000), now = new Date();
  const t = d.toLocaleTimeString([], { hour: "numeric", minute: "2-digit" });
  const day = new Date(now.getFullYear(), now.getMonth(), now.getDate()), dd = new Date(d.getFullYear(), d.getMonth(), d.getDate());
  const diff = Math.round((day - dd) / 864e5);
  if (diff === 0) return "Today " + t; if (diff === 1) return "Yesterday";
  if (diff > 1 && diff < 7) return d.toLocaleDateString([], { weekday: "short" });
  return d.toLocaleDateString([], d.getFullYear() === now.getFullYear() ? { month: "short", day: "numeric" } : { month: "short", day: "numeric", year: "numeric" });
}
// Build 87: day and time in full, to compare two files. Empty: not known.
const fmtWhen = sec => sec ? new Date(sec * 1000).toLocaleString([], { dateStyle: "medium", timeStyle: "short" }) : "";
const baseName = p => String(p || "").replace(/[\\/]+$/, "").split(/[\\/]/).pop() || p;

/* ================= TRANSFERS (Home) and the operation bar (This PC) ================= */
const trSec = $$("section", homeMain).find(s => /Transfers/.test(s.querySelector("h2")?.textContent || ""));
const trCount = trSec.querySelector("h2 + span");
const trTpl = [...trSec.children].slice(1).map(r => r.outerHTML);
[...trSec.children].slice(1).forEach(r => r.remove()); trSec.hidden = true;
const TRM = new Map(); // key -> row
const FILE_KINDS = new Set(["copy", "move", "extract", "dupes"]);
function groupOf(t) { if (t.src === "job" && (FILE_KINDS.has(t.kind) || (t.kind === "zip" && !/iPhone/.test(t.label)))) return "file"; return "tr"; }
// Build 75 (NX075-08): the phases of a running save are all "running"; the phase itself is shown in the row.
const PHASES = { preparing: "Preparing…", reconnecting: "Reconnecting…", switching: "Moving to the cable…", pausing: "Pausing…",
  finishing: "Finishing…", verifying: "Verifying…", publishing: "Finishing…" };
// Build 79 (NX079-04): only these three end a row. Any other word, also one this window doesn't know yet, is a
// transfer that goes on, so its row and its Cancel stay.
const ENDED = new Set(["done", "failed", "cancelled"]);
function normState(s) { return ENDED.has(s) || s === "paused" || s === "conflict" ? s : "running"; }
const ACTIVE = new Set(["running", "paused", "conflict"]);
// Why a save stands still, in a few words; the row's tooltip and a message have the whole sentence.
const HELD = { away: "iPhone not reachable", changed: "changed on the iPhone", denied: "the iPhone refused", restarted: "NewExplorer was restarted",
  disk: "couldn't write", busy: "in use by another program" };
// What the first button of a row does now: icon, words, action. Null: no button.
function pauseOf(t) {
  if (t.src === "phone" || ENDED.has(t.state) || t.cancelling) return null;
  if (t.state === "paused" && t.reason === "changed") return ["retry", "Start again", "again"];
  if (t.state === "paused" && t.reason === "check") return ["retry", "Check again", "resume"];
  if (t.state === "paused" || t.phase === "pausing") return ["play", "Resume", "resume"];
  if (t.src === "save") return t.can_pause ? ["pause", "Pause", "pause"] : null;
  if (t.pause === "no" || (t.pause === "item" && t.index >= t.count)) return null;
  return ["pause", t.pause === "item" ? "Pause after this file" : "Pause", "pause"];
}
function trTitle(t) {
  if (t.src === "job") return t.label || t.name;
  const more = t.count > 1 ? ` (${t.index} of ${t.count})` : "";
  if (t.src === "save") return `${t.name}${more} → ${baseName(ST && ST.shared_root) || "PC"}`;
  return `${t.name}${more} → ${t.direction === "PC to iPhone" ? "iPhone" : "PC"}`;
}
function pctOf(t) { return t.total > 0 ? Math.min(100, 100 * t.bytes / t.total) : 0; }
function statText(t) {
  const p = Math.floor(pctOf(t));
  if (t.cancelling && !ENDED.has(t.state)) return "Cancelling…";
  if (t.state === "paused" && t.reason === "check") return "Copied · not checked yet";
  if (t.state === "paused") return `${p}% · Paused` + (HELD[t.reason] ? " · " + HELD[t.reason] : "");
  if (t.state === "conflict") return "Waiting for your choice";
  if (t.state === "failed") return "Failed" + (t.error ? " · " + t.error : "");
  if (t.state === "cancelled") return "Cancelled";
  const parts = [];
  if (PHASES[t.phase]) parts.push(PHASES[t.phase]);
  if (t.count > 3 && t.src === "job") parts.push(`${Math.max(0, t.index - 1)} of ${t.count}`); else if (t.total > 0) parts.push(p + "%");
  if (t.speed > 0) { parts.push(fmtSpeed(t.speed)); if (t.total > t.bytes) { const s = Math.round((t.total - t.bytes) / t.speed); parts.push(s < 60 ? `${Math.max(1, s)} s left` : `${Math.round(s / 60)} min left`); } }
  return parts.join(" · ") || "Starting…";
}
function trIcon(t) { return t.kind === "zip" || /\.zip$/i.test(t.name) ? "archive" : "picture"; }
function makeTrRow(t) {
  const holder = document.createElement("div"); holder.innerHTML = trTpl[trIcon(t) === "picture" ? 0 : 1]; const el = holder.firstElementChild;
  el.classList.add("tr"); el.querySelector(".bar").style.width = "0%";
  const spans = $$("span", el.querySelector("div[style*='justify-content: space-between']"));
  const ctl = document.createElement("div"); ctl.className = "ctl";
  ctl.innerHTML = `<button class="ib tp" aria-label="Pause">${SVG.pause}</button><button class="ib tc" aria-label="Cancel">${SVG.x}</button>`;
  el.appendChild(ctl);
  const r = { el, name: spans[0], stat: spans[1], bar: el.querySelector(".bar"), t };
  ctl.querySelector(".tp").onclick = () => trControl(r, "pause");
  ctl.querySelector(".tc").onclick = () => trControl(r, "cancel");
  if (t.src === "phone") ctl.hidden = true;
  trSec.hidden = false; trSec.children[0].after(el);
  const h = el.offsetHeight; el.classList.add("collapse"); el.style.height = "0px"; el.style.opacity = "0"; el.style.marginBottom = "-16px"; el.offsetWidth;
  el.style.height = h + "px"; el.style.opacity = "1"; el.style.marginBottom = "0px"; setTimeout(() => { el.classList.remove("collapse"); el.style.height = ""; }, 360);
  return r;
}
async function trControl(r, what) {
  const t = r.t;
  try {
    if (what === "pause") {
      if (t.state === "failed") { trRemove(r); return; }
      const c = pauseOf(t); if (!c) return;
      await api(t.src === "save" ? `/_nx_ui/transfer/${c[2]}?id=${q(t.id)}` : `/_nx_ui/jobs/control?id=${q(t.id)}&action=${c[2]}`, { method: "POST" });
    } else if (t.state === "failed" || t.state === "done" || t.state === "cancelled") trRemove(r);
    else if (t.src === "job") await api(`/_nx_ui/jobs/control?id=${q(t.id)}&action=cancel`, { method: "POST" });
    else if (t.src === "save") await api(`/_nx_ui/transfer/cancel?id=${q(t.id)}`, { method: "POST" });
    pollSoon();
  } catch (e) {
    // The engine says what is true: too late to cancel, not at this moment, no iPhone to go on with.
    if (e.status === 409) { toast("warn", e.message); pollSoon(); } else fail(e);
  }
}
function trRemove(r) {
  if (r.gone) return; r.gone = true; const el = r.el; el.style.height = el.offsetHeight + "px"; el.classList.add("collapse"); el.offsetWidth;
  el.style.height = "0px"; el.style.marginTop = "-16px"; el.style.opacity = "0";
  setTimeout(() => { el.remove(); TRM.delete(r.t.key); trCountText(); }, 340);
}
function trCountText() {
  trSec.hidden = !TRM.size; // Build 87: the card is there while something runs or has just ended
  const rs = [...TRM.values()].filter(r => !r.gone && r.t.group === "tr" || !r.gone && r.t.src === "job");
  const run = rs.filter(r => ACTIVE.has(r.t.state)).length, done = rs.filter(r => r.t.state === "done").length;
  const waiting = rs.some(r => r.t.state === "unknown");
  trCount.textContent = waiting ? "Waiting for status" : run ? `${run} running` : done && done === rs.length ? "All done" : rs.length ? `${done} of ${rs.length} completed` : "Nothing running";
}
// Build 87: how a copy ended: "8 copied, 2 skipped", and the folder it went to. Null for other work.
function copyEnd(t) {
  const r = t.result; if (t.state !== "done" || !r || !(t.kind === "copy" || t.kind === "move" || t.kind === "upload")) return null;
  const words = [r.files || !r.skipped ? `${r.files || 0} ${t.kind === "move" ? "moved" : "copied"}` : "", r.skipped ? `${r.skipped} skipped` : ""].filter(Boolean).join(", ");
  return { words, show: r.dest ? () => homeOpen(r.dest) : r.root ? () => phoneShow(r.root, r.folder || "/") : null };
}
function paintTr(r) {
  const t = r.t, el = r.el;
  r.name.textContent = trTitle(t);
  el.classList.toggle("paused", t.state === "paused"); el.classList.toggle("fail", t.state === "failed"); el.classList.toggle("ask", t.state === "conflict");
  el.classList.toggle("cancel", t.state === "cancelled");
  if (t.state === "done") { if (!el.classList.contains("done")) { el.classList.add("done"); r.stat.innerHTML = `<span class="st">${SVG.chk}${esc(copyEnd(t)?.words || "Done")}</span>`; } r.bar.style.width = "100%"; return; }
  r.bar.style.width = (t.count > 3 && t.src === "job" && !(t.total > 0) ? 100 * Math.max(0, t.index - 1) / t.count : pctOf(t)) + "%";
  r.stat.textContent = statText(t);
  r.stat.title = t.note || "";
  // Standing still, the buttons stay in sight: nothing goes on by itself.
  el.classList.toggle("show-ctl", t.state === "paused");
  const tp = el.querySelector(".tp"), c = pauseOf(t);
  if (t.state === "failed") { tp.hidden = false; tp.innerHTML = SVG.x; tp.setAttribute("aria-label", "Dismiss"); el.querySelector(".tc").hidden = true; }
  else {
    tp.hidden = !c;
    if (c && tp.dataset.as !== c[1]) { tp.dataset.as = c[1]; tp.innerHTML = SVG[c[0]]; tp.setAttribute("aria-label", c[1]); tp.title = c[1]; }
  }
  // Once for each time a save stops for a reason of its own.
  const reason = t.state === "paused" && t.reason !== "asked" && t.note ? t.reason : "";
  if (reason && r.why !== reason) toast("warn", t.note);
  r.why = reason;
}
// One sound per real state change the engine reports.
function trSound(t, from) {
  if (quietPoll) return;
  const file = t.group === "file";
  if (from === undefined) { if (!file && ACTIVE.has(t.state)) sfx("tStart"); return; }
  if (t.state === from) return;
  if (t.state === "paused") sfx("tPause");
  else if (from === "paused" && t.state === "running") sfx("tResume");
  else if (t.state === "conflict") sfx("warn");
  else if (t.state === "done") {
    if (file) sfx(t.count === 1 && t.kind === "copy" ? "fCopy" : t.count === 1 && t.kind === "move" ? "fMove" : "fDone");
    else { const more = [...TRM.values()].some(r => r.t !== t && r.t.group === "tr" && ACTIVE.has(r.t.state)); sfx(more ? "tDone" : "tAll", "tDone"); }
  } else if (t.state === "failed") sfx(file ? "fFail" : "tFail");
  else if (t.state === "cancelled") sfx(file ? "fCancel" : "tCancel");
}
let quietPoll = true, pendingOp = null;
const jobWaiters = new Map(); // job id -> resolve(final job)
const endedJobs = new Map();
function onJobEnd(id) {
  const result = endedJobs.get("j" + id);
  return result ? Promise.resolve(result) : new Promise(res => jobWaiters.set(id, res));
}
function ingest(list, reported = new Set()) {
  const seen = new Set();
  for (const t of list) {
    if (!t.id || endedJobs.has(t.key)) continue;
    seen.add(t.key); t.group = groupOf(t);
    let r = TRM.get(t.key);
    if (!r) {
      if (!ACTIVE.has(t.state) && !(t.src === "job")) continue; // old finished iPhone transfers aren't news
      r = makeTrRow(t); TRM.set(t.key, r); trSound(t, ACTIVE.has(t.state) ? undefined : "running");
    } else { const from = r.t.state; r.t = t; trSound(t, from); }
    r.missing = 0;
    if (r.gone) continue;
    paintTr(r);
    if (!ACTIVE.has(t.state) && !r.ended) {
      r.ended = true; homeLook();
      const end = quietPoll ? null : copyEnd(t); if (end) toast("ok", end.words, end.show && { label: "Show in folder", run: end.show });
      endedJobs.set(t.key, t);
      if (endedJobs.size > 256) endedJobs.delete(endedJobs.keys().next().value);
      if (t.src === "job") { api(`/_nx_ui/jobs/control?id=${q(t.id)}&action=dismiss`, { method: "POST" }).catch(() => {}); const w = jobWaiters.get(t.id); if (w) { jobWaiters.delete(t.id); w(t); } }
      setTimeout(() => trRemove(r), t.state === "done" ? 12000 : t.state === "cancelled" ? 3000 : 30000);
    }
    if (t.state === "conflict") askConflict(t);
    let mine = false; if (t.id === pendingOp) { pendingOp = null; OPID = null; mine = true; }
    if (OPID === t.id || (!OPID && t.src === "job" && (mine || ACTIVE.has(t.state)))) showOp(t);
  }
  for (const [key, r] of TRM) {
    if (r.gone || r.ended || seen.has(key) || !reported.has(r.t.src)) continue;
    // One absent result is not completion. Keep the ID available for a later authoritative result.
    r.missing = (r.missing || 0) + 1;
    if (r.missing >= 2) {
      r.t = {...r.t, state:"unknown", speed:0};
      r.stat.textContent = "Waiting for status";
      if (OPID === r.t.id) cbStat.textContent = r.stat.textContent;
    }
  }
  // keep at most five rows
  const rows = [...TRM.values()].filter(r => !r.gone);
  rows.filter(r => r.ended).slice(0, Math.max(0, rows.length - 5)).forEach(trRemove);
  trCountText(); quietPoll = false;
  const running = [...TRM.values()].find(r => !r.gone && ACTIVE.has(r.t.state));
  pillTransfer(running ? running.t : null);
}
let pollT = 0, lastActive = 0, pollSequence = 0, appliedPoll = 0;
function pollSoon() { clearTimeout(pollT); pollT = setTimeout(pollTransfers, 150); }
async function pollTransfers() {
  const sequence = ++pollSequence;
  clearTimeout(pollT);
  const list = [];
  try {
    const [j, s, p] = await Promise.all([api("/_nx_ui/jobs"), api("/_nx_ui/transfer").catch(() => null), api("/_nx_ui/phone-transfers").catch(() => null)]);
    if (sequence <= appliedPoll) return;
    appliedPoll = sequence;
    for (const x of j.jobs || []) list.push({ key: "j" + x.id, src: "job", id: x.id, kind: x.kind, label: x.label, name: x.name, index: x.index, count: x.count, bytes: x.bytes, total: x.total, speed: x.speed, phase: x.state, state: normState(x.state), pause: x.pause, error: x.error, result: x.result, conflict: x.conflict });
    if (s && s.id && s.state !== "idle") list.push({ key: "s" + s.id, src: "save", id: s.id, kind: "save", name: s.name, index: s.index, count: s.count, bytes: s.bytes, total: s.total || 0, speed: s.speed, phase: s.state, state: normState(s.state), reason: s.reason, note: s.note, can_pause: s.can_pause, cancelling: s.cancel_requested });
    for (const x of Array.isArray(p) ? p : []) list.push({ key: "p" + x.id, src: "phone", id: x.id, kind: "phone", name: x.name, direction: x.direction, index: x.index, count: x.count, bytes: x.bytes, total: x.total || 0, speed: x.speed, phase: x.state, state: normState(x.state) });
    ingest(list, new Set(["job", ...(s ? ["save"] : []), ...(Array.isArray(p) ? ["phone"] : [])]));
  } catch (e) {}
  if (sequence !== pollSequence) return;
  const busy = list.some(t => ACTIVE.has(t.state)); if (busy) lastActive = Date.now();
  pollT = setTimeout(pollTransfers, document.hidden ? 5000 : Date.now() - lastActive < 4000 ? 500 : 2000);
}

/* conflicts: the engine waits until you choose */
const askEl = $("#ask"); let asking = null, askSent = false, askHide = 0;
function askConflict(t) {
  // The one before may still be on its way out. Its end must not take this one along.
  if (asking || !t.conflict) return; clearTimeout(askHide); asking = t.id; const c = t.conflict, where = /^[\\/]*$/.test(c.dest_dir) ? "this place" : baseName(c.dest_dir);
  $("#askT").textContent = "Name already exists";
  $("#askP").innerHTML = `“${esc(c.name)}” already exists in <b>${esc(where)}</b>. ${esc(c.no_replace || "Replace overwrites it.")} Keep both adds a number to the new copy.`;
  $("#askRows").innerHTML = [["New", c.is_dir, c.src_size, c.src_mtime], ["There", c.dst_is_dir, c.dst_size, c.dst_mtime]]
    .map(([a, dir, size, sec]) => `<dt>${a}</dt><dd>${esc([dir ? "Folder" : fmtSize(size), fmtWhen(sec)].filter(Boolean).join(" · "))}</dd>`).join("");
  $("[data-c=replace]", askEl).hidden = !!c.no_replace;
  // Off each time it asks, and not there when this is the only file.
  $("#askAll").checked = false; $("#askAllRow").hidden = !(t.count > 1);
  askEl.hidden = false; requestAnimationFrame(() => askEl.classList.add("on")); $("[data-c=keep]", askEl).focus();
}
$$("[data-c]", askEl).forEach(b => b.addEventListener("click", async () => {
  const id = asking; if (!id || askSent) return; askSent = true;
  askEl.classList.remove("on"); askHide = setTimeout(() => { askEl.hidden = true; }, 220);
  try {
    if (b.dataset.c === "stop") await api(`/_nx_ui/jobs/control?id=${q(id)}&action=cancel`, { method: "POST" });
    else await api(`/_nx_ui/jobs/answer?id=${q(id)}`, { method: "POST", json: { choice: b.dataset.c, all: $("#askAll").checked } });
  } catch (e) { fail(e); }
  // What was asked for before this answer still has the old question in it.
  appliedPoll = pollSequence; asking = null; askSent = false; pollSoon();
}));

/* operation bar on This PC: the latest job, one at a time */
const pcPage = pages.thispc;
const cbar = $(".cb", pcPage);
const cbLabel = $$("span", cbar)[0], cbStat = $$("span", cbar)[1], cbBar = $(".bar", cbar), cbBtn = $(".btn", cbar); cbBtn.classList.add("cbtn");
let OPID = null, opHideT = 0;
function showOp(t) {
  if (t.src !== "job") return;
  if (OPID !== t.id) {
    OPID = t.id; clearTimeout(opHideT); cbar.classList.remove("done", "cancel", "fail", "paused");
    cbBar.style.transition = "none"; cbBar.style.width = "0%"; cbBar.offsetWidth; cbBar.style.transition = "";
    if (cbar.hidden) { cbar.hidden = false; anim(cbar, [{ opacity: 0, transform: "translateY(10px)" }, { opacity: 1, transform: "none" }], 280); requestAnimationFrame(() => layoutPanes(false)); }
  }
  cbLabel.textContent = t.label;
  cbar.classList.toggle("paused", t.state === "paused");
  if (t.state === "done") { cbar.classList.add("done"); cbBar.style.width = "100%"; cbStat.innerHTML = `<span class="st">${SVG.chk}${esc(copyEnd(t)?.words || "Done")}</span>`; }
  else if (t.state === "failed") { cbar.classList.add("fail"); cbStat.textContent = t.error || "Failed"; }
  else if (t.state === "cancelled") { cbar.classList.add("cancel"); cbStat.textContent = "Cancelled"; }
  else { cbBar.style.width = (t.total > 0 ? pctOf(t) : t.count ? 100 * Math.max(0, t.index - 1) / t.count : 0) + "%"; cbStat.textContent = statText(t); }
  if (!ACTIVE.has(t.state)) { clearTimeout(opHideT); opHideT = setTimeout(() => { if (OPID === t.id) { OPID = null; anim(cbar, [{ opacity: 1 }, { opacity: 0, transform: "translateY(10px)" }], 220, { fill: "forwards" }).finished.then(a => { if (!OPID) { cbar.hidden = true; layoutPanes(false); } cbar.getAnimations && cbar.getAnimations().forEach(x => x.cancel()); }); } }, t.state === "failed" ? 8000 : 4000); }
}
cbBtn.addEventListener("click", async () => { if (!OPID) return; try { await api(`/_nx_ui/jobs/control?id=${q(OPID)}&action=cancel`, { method: "POST" }); pollSoon(); } catch (e) { fail(e); } });
async function startJob(path, body, what) {
  try { const r = await api(path, { method: "POST", json: body }); pendingOp = r.id; pollSoon(); return r.id; }
  catch (e) { fail(e, what); return null; }
}


/* ================= THIS PC: drives, panes, tabs, files ================= */
const panesEl = $(".panes", pcPage), tabsEl = $("#tabs", pcPage);
const ext = n => { const i = String(n).lastIndexOf("."); return i > 0 ? n.slice(i + 1).toLowerCase() : ""; };
// Build 67: PDF and 3D files get thumbnails too (drawn by the engine), like on the iPhone.
const THUMB_EXT = new Set(["jpg", "jpeg", "png", "heic", "heif", "gif", "bmp", "webp", "tif", "tiff", "mp4", "mov", "m4v", "avi", "mkv", "wmv", "pdf", "stl", "obj", "3mf", "step", "stp", "iges", "igs", "scad"]);
function esc(s) { return String(s).replace(/[&<>"]/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c])); }
/* Build 67: file icons like the iPhone app's (FileIcon.style): a tinted rounded tile with the
   type's symbol in its colour and a short tag strip at the bottom; folders are a teal folder. */
const IOSC = { teal: "#30B0C7", indigo: "#5856D6", mint: "#00C7BE", cyan: "#32ADE6", blue: "#007AFF", orange: "#FF9500", brown: "#A2845E", red: "#FF3B30", green: "#34C759", purple: "#AF52DE", pink: "#FF2D55", gray: "#8E8E93" };
const GLYPH = {
  folder: '<path d="M2.5 6.5A2.5 2.5 0 0 1 5 4h4.2c.6 0 1.2.25 1.6.7L12.3 6.3H19a2.5 2.5 0 0 1 2.5 2.5v8.7A2.5 2.5 0 0 1 19 20H5a2.5 2.5 0 0 1-2.5-2.5z"/>',
  photo: '<path fill-rule="evenodd" d="M5 4h14a2.5 2.5 0 0 1 2.5 2.5v11A2.5 2.5 0 0 1 19 20H5a2.5 2.5 0 0 1-2.5-2.5v-11A2.5 2.5 0 0 1 5 4zm3.2 3.4a1.9 1.9 0 1 0 0 3.8 1.9 1.9 0 0 0 0-3.8zM4.5 17.2l4.6-4.8 3 3 4-4.6 3.4 4v1.9c0 .4-.3.8-.8.8H5.3c-.4 0-.8-.3-.8-.8z"/>',
  film: '<path fill-rule="evenodd" d="M5 3.5h14A1.5 1.5 0 0 1 20.5 5v14a1.5 1.5 0 0 1-1.5 1.5H5A1.5 1.5 0 0 1 3.5 19V5A1.5 1.5 0 0 1 5 3.5zM5.3 5.5v1.8h1.8V5.5zm0 3.7V11h1.8V9.2zm0 3.8v1.8h1.8V13zm0 3.7v1.8h1.8v-1.8zm11.6-11.2v1.8h1.8V5.5zm0 3.7V11h1.8V9.2zm0 3.8v1.8h1.8V13zm0 3.7v1.8h1.8v-1.8z"/>',
  music: '<path d="M19 3.2v11.6a3.2 3.2 0 1 1-1.8-2.9V7.4l-7.6 1.7v7.6a3.2 3.2 0 1 1-1.8-2.9V6.2c0-.5.3-.9.8-1z"/>',
  docrich: '<path fill-rule="evenodd" d="M6.5 2.5h7.3L19.5 8.2v11.3a2 2 0 0 1-2 2h-11a2 2 0 0 1-2-2v-15a2 2 0 0 1 2-2zm6.7 1.2v3.8c0 .7.5 1.2 1.2 1.2h3.8zM7.5 12.3v5.4h9l-3-3.8-2.3 2.8-1.5-1.8z"/>',
  doctext: '<path fill-rule="evenodd" d="M6.5 2.5h7.3L19.5 8.2v11.3a2 2 0 0 1-2 2h-11a2 2 0 0 1-2-2v-15a2 2 0 0 1 2-2zm6.7 1.2v3.8c0 .7.5 1.2 1.2 1.2h3.8zM7.6 11.6v1.4h8.8v-1.4zm0 2.9v1.4h8.8v-1.4zm0 2.9v1.4h6v-1.4z"/>',
  doc: '<path fill-rule="evenodd" d="M6.5 2.5h7.3L19.5 8.2v11.3a2 2 0 0 1-2 2h-11a2 2 0 0 1-2-2v-15a2 2 0 0 1 2-2zm6.7 1.2v3.8c0 .7.5 1.2 1.2 1.2h3.8z"/>',
  cube: '<path d="M12 2.3l8.4 4.6L12 11.5 3.6 6.9z"/><path d="M3 8.1l8.3 4.6v9L3 17.1z" opacity=".75"/><path d="M21 8.1v9l-8.3 4.6v-9z" opacity=".5"/>',
  cubeT: '<path fill="none" stroke="currentColor" stroke-width="1.7" stroke-linejoin="round" d="M12 2.6l8.2 4.6v9.6L12 21.4l-8.2-4.6V7.2zM3.8 7.2L12 11.8l8.2-4.6M12 11.8v9.6"/>',
  cubeTF: '<path d="M12 2.3l8.4 4.6L12 11.5 3.6 6.9z" opacity=".55"/><path fill="none" stroke="currentColor" stroke-width="1.7" stroke-linejoin="round" d="M12 2.6l8.2 4.6v9.6L12 21.4l-8.2-4.6V7.2zM3.8 7.2L12 11.8l8.2-4.6M12 11.8v9.6"/>',
  ruler: '<path fill-rule="evenodd" d="M2.8 16.2L16.2 2.8a1.2 1.2 0 0 1 1.7 0l3.3 3.3a1.2 1.2 0 0 1 0 1.7L7.8 21.2a1.2 1.2 0 0 1-1.7 0l-3.3-3.3a1.2 1.2 0 0 1 0-1.7zm4.6-1.8l1.1-1.1 1.6 1.6-1.1 1.1zm3-3l1.1-1.1 2.3 2.3-1.1 1.1zm3-3l1.1-1.1 1.6 1.6-1.1 1.1zm3-3l1.1-1.1 2.3 2.3-1.1 1.1z"/>',
  gear: '<path fill-rule="evenodd" d="M10.6 2h2.8l.5 2.6 1.7.7 2.2-1.5 2 2-1.5 2.2.7 1.7 2.6.5v2.8l-2.6.5-.7 1.7 1.5 2.2-2 2-2.2-1.5-1.7.7-.5 2.6h-2.8l-.5-2.6-1.7-.7-2.2 1.5-2-2 1.5-2.2-.7-1.7L2 13.4v-2.8l2.6-.5.7-1.7-1.5-2.2 2-2 2.2 1.5 1.7-.7zM12 8.6a3.4 3.4 0 1 0 0 6.8 3.4 3.4 0 0 0 0-6.8z"/>',
  archive: '<path d="M3 4.5A1.5 1.5 0 0 1 4.5 3h15A1.5 1.5 0 0 1 21 4.5V7a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1z"/><path fill-rule="evenodd" d="M4 9.5h16v9A2.5 2.5 0 0 1 17.5 21h-11A2.5 2.5 0 0 1 4 18.5zm5 2.5v1.6h6V12z"/>',
  table: '<path fill-rule="evenodd" d="M5 3.5h14A2.5 2.5 0 0 1 21.5 6v12a2.5 2.5 0 0 1-2.5 2.5H5A2.5 2.5 0 0 1 2.5 18V6A2.5 2.5 0 0 1 5 3.5zM4.3 9.3v3.4h4.9V9.3zm6.7 0v3.4h8.7V9.3zm-6.7 5.2v3.6c0 .4.3.6.6.6h4.3v-4.2zm6.7 0v4.2h8.1c.3 0 .6-.2.6-.6v-3.6z"/>',
  play: '<path fill-rule="evenodd" d="M5 4h14a2.5 2.5 0 0 1 2.5 2.5v11A2.5 2.5 0 0 1 19 20H5a2.5 2.5 0 0 1-2.5-2.5v-11A2.5 2.5 0 0 1 5 4zm5 4.3v7.4l6-3.7z"/>',
  sliders: '<path d="M3 6.2h9.2a2.6 2.6 0 0 1 5 0H21v1.6h-3.8a2.6 2.6 0 0 1-5 0H3zm0 10h2.8a2.6 2.6 0 0 1 5 0H21v1.6H10.8a2.6 2.6 0 0 1-5 0H3z"/>',
  terminal: '<path fill-rule="evenodd" d="M5 3.5h14A2.5 2.5 0 0 1 21.5 6v12a2.5 2.5 0 0 1-2.5 2.5H5A2.5 2.5 0 0 1 2.5 18V6A2.5 2.5 0 0 1 5 3.5zm1.8 4.3l-1 1.2 3.3 2.9-3.3 2.9 1 1.2 4.6-4.1zm5.2 7.1v1.6h5.4v-1.6z"/>',
  box: '<path d="M12 2.5l8.6 4-3.2 1.6-8.8-4.2zM7 4.7l8.8 4.2L12 10.8 3.4 6.5z"/><path d="M3 8.1l8.2 4.1v9.3L3 17.4zm18 0v9.3l-8.2 4.1v-9.3z" opacity=".8"/>',
  code: '<path d="M8.2 6.3l1.2 1.2L4.9 12l4.5 4.5-1.2 1.2L2.5 12zm7.6 0L21.5 12l-5.7 5.7-1.2-1.2 4.5-4.5-4.5-4.5zM13.1 4l1.6.4-3.8 15.6-1.6-.4z"/>',
};
const EXT_SETS = {
  img: "jpg jpeg png heic heif gif bmp webp tif tiff ico svg avif raw dng cr2 nef arw psd",
  vid: "mp4 mov m4v avi mkv wmv webm flv mpg mpeg 3gp ts mts m2ts",
  aud: "mp3 m4a aac wav flac ogg opus wma aiff aif alac amr",
  code: "c h cpp hpp cc cs java js mjs ts tsx jsx py rb go rs swift kt m mm php html htm css scss lua pl r sql vue dart ino",
  txt: "txt log rtf csv tsv text",
  arc: "zip rar 7z tar tgz gz bz2 xz zst iso cab tbz2 txz lz lzma",
  cad: "step stp iges igs brep",
  m3d: "stl obj 3mf ply glb gltf fbx dae amf off",
};
const EXT_KIND = {};
for (const k in EXT_SETS) EXT_SETS[k].split(" ").forEach(e => { if (!EXT_KIND[e]) EXT_KIND[e] = k; });
function fileStyle(name, dir) {
  if (dir) return { g: "folder", c: IOSC.teal, tag: null };
  const lower = String(name).toLowerCase(), e = ext(lower);
  const tag = f => !e ? f : e === "jpeg" ? "JPG" : e === "markdown" ? "MD" : e === "gcode" ? "GCODE" : e.slice(0, 4).toUpperCase();
  if (e === "md" || e === "markdown") return { g: "docrich", c: IOSC.indigo, tag: "MD" };
  if (e === "scad") return { g: "cubeTF", c: IOSC.mint, tag: "SCAD" };
  if (EXT_KIND[e] === "cad") return { g: "cube", c: IOSC.cyan, tag: tag("CAD") };
  if (EXT_KIND[e] === "m3d") return { g: "cubeT", c: IOSC.blue, tag: tag("3D") };
  if (e === "dxf") return { g: "ruler", c: IOSC.teal, tag: "DXF" };
  if (["gcode", "gco", "g", "nc", "cnc", "tap", "mpf"].includes(e)) return { g: "gear", c: IOSC.orange, tag: tag("CNC") };
  if (lower.endsWith(".tar.gz")) return { g: "archive", c: IOSC.brown, tag: "TGZ" };
  if (EXT_KIND[e] === "arc") return { g: "archive", c: IOSC.brown, tag: tag("ARC") };
  if (e === "pdf") return { g: "docrich", c: IOSC.red, tag: "PDF" };
  if (["csv", "tsv", "xls", "xlsx", "numbers", "ods"].includes(e)) return { g: "table", c: IOSC.green, tag: tag("XLS") };
  if (["ppt", "pptx", "key", "odp"].includes(e)) return { g: "play", c: IOSC.orange, tag: tag("PPT") };
  if (["doc", "docx", "pages", "rtf", "rtfd", "odt"].includes(e)) return { g: "doctext", c: IOSC.blue, tag: tag("DOC") };
  if (["json", "jsonl", "ndjson", "geojson", "yaml", "yml", "toml", "ini", "cfg", "conf", "config", "env", "plist", "xml", "properties", "reg"].includes(e) || lower === ".env" || lower === ".gitignore" || lower === ".editorconfig") return { g: "sliders", c: IOSC.indigo, tag: tag("CFG") };
  if (["sh", "bash", "zsh", "fish", "ps1", "bat", "cmd"].includes(e)) return { g: "terminal", c: IOSC.green, tag: tag("SH") };
  if (["ipa", "dmg", "pkg", "deb", "exe", "msi", "apk", "appx", "msix"].includes(e)) return { g: "box", c: IOSC.orange, tag: tag("APP") };
  const k = EXT_KIND[e];
  if (k === "img") return { g: "photo", c: IOSC.blue, tag: tag("IMG") };
  if (k === "vid") return { g: "film", c: IOSC.purple, tag: tag("VID") };
  if (k === "aud") return { g: "music", c: IOSC.pink, tag: tag("AUD") };
  if (k === "code") return { g: "code", c: IOSC.purple, tag: tag("CODE") };
  if (k === "txt") return { g: "doctext", c: IOSC.gray, tag: tag("TXT") };
  return { g: "doc", c: IOSC.gray, tag: e ? tag("") : null };
}
// The icon tile, `side` pixels square (the iPhone's list rows use 44, its grid 96).
function typeIcon(name, dir, side) {
  const st = fileStyle(name, dir), z = side / 36;
  if (dir) return `<span class="ftype fold" style="--c:${st.c};width:${side}px;height:${side}px"><svg viewBox="0 0 24 24" width="${Math.round(26 * z)}" height="${Math.round(26 * z)}" fill="currentColor" aria-hidden="true">${GLYPH.folder}</svg></span>`;
  const g = Math.round((st.tag ? 15 : 19) * z), fs = (7.5 * Math.min(z, 1.6)).toFixed(1);
  return `<span class="ftype" style="--c:${st.c};width:${side}px;height:${side}px;border-radius:${Math.round(side * 0.22)}px"><span class="fg"><svg viewBox="0 0 24 24" width="${g}" height="${g}" fill="currentColor" aria-hidden="true">${GLYPH[st.g] || GLYPH.doc}</svg></span>${st.tag ? `<b style="font-size:${fs}px">${esc(st.tag)}</b>` : ""}</span>`;
}
function badgeHTML(e) { return typeIcon(e ? "file." + e : "file", false, 32); }
// This PC's files that get a thumbnail (not the iPhone's, and not inside an archive).
const thumbable = it => !it.dir && !it.arc && !it.phone && THUMB_EXT.has(ext(it.name));
function rowHTML(it, i) {
  let ic = typeIcon(it.name, it.dir, 36);
  if (it.path && thumbable(it)) ic = `<span class="rthumb ph${ext(it.name) === "pdf" ? " tpdf" : ""}" data-i="${i}">${ic}</span>`;
  const st = i < 30 ? `animation-delay: ${(i * 0.025).toFixed(3)}s` : "animation: none";
  return `<div class="row" draggable="true" data-i="${i}" style="${st}"><div style="width: 36px; display: flex; justify-content: center; flex-shrink: 0">${ic}</div><div style="min-width: 0; flex-grow: 1"><div class="nm" style="white-space: nowrap; overflow: hidden; text-overflow: ellipsis; font-weight: 500">${esc(it.name)}</div><div class="meta">${esc(metaOf(it))}</div></div>${rowCols(it)}</div>`;
}
// Build 70: the columns that Compact shows in place of the second line (hidden in Normal).
const RHEAD = `<div class="rhead" aria-hidden="true"><span>Name</span><span class="rc rdate">Date modified</span><span class="rc rtype">Type</span><span class="rc rsize">Size</span></div>`;
function typeName(it) {
  if (it.dir) return "Folder";
  const e = ext(it.name);
  return e ? e.toUpperCase() + " file" : "File";
}
function rowCols(it) {
  if (it.note || it.place) return `<span class="rc rwide">${esc(metaOf(it))}</span>`;
  return `<span class="rc rdate">${esc(fmtDate(it.mtime) || "")}</span><span class="rc rtype">${esc(typeName(it))}</span><span class="rc rsize">${it.dir ? "" : esc(fmtSize(it.size) || "")}</span>`;
}
function metaOf(it) {
  if (it.note) return (it.ocr ? "Text in picture · " : "") + "in " + it.note;
  if (it.place) return it.place;
  const d = fmtDate(it.mtime);
  return it.dir ? d : [d, fmtSize(it.size)].filter(Boolean).join(" · ");
}
function thumbHTML(it, i) {
  const st = i < 30 ? `animation-delay: ${(i * 0.025).toFixed(3)}s` : "animation: none";
  const icon = typeIcon(it.name, it.dir, 56);
  // Build 67: the type icon shows until the thumbnail arrives, and stays if there's none.
  if (thumbable(it)) return `<div class="thumb ph tth${ext(it.name) === "pdf" ? " tpdf" : ""}" draggable="true" data-i="${i}" data-name="${esc(it.name)}" title="${esc(it.name)}" style="${st}">${icon}<small>${esc(it.name)}</small></div>`;
  return `<div class="thumb ftile" draggable="true" data-i="${i}" data-name="${esc(it.name)}" title="${esc(it.name)}" style="${st}">${icon}<small>${esc(it.name)}</small></div>`;
}

/* thumbnails: fixed cells, a placeholder, at most four loads at once, only for cells in view.
   Build 63: This PC and iPhone Photos each have their own queue, so This PC never waits behind
   iPhone pictures, and the iPhone's loads stop when you leave Photos. */
function thumbLoader(max) {
  const L = { q: [], busy: 0, live: new Set() };
  L.pump = () => {
    while (L.busy < max && L.q.length) {
      const el = L.q.shift(); if (!el.isConnected || !el.dataset.src) continue;
      L.busy++;
      const img = new Image(), src = el.dataset.src, job = { img, dead: false };
      L.live.add(job);
      const done = ok => {
        if (job.dead) return; job.dead = true; L.live.delete(job); L.busy--;
        if (ok && el.isConnected) { el.style.backgroundImage = `url("${src}")`; el.classList.remove("ph"); el.classList.add("img-in"); } else if (el.isConnected) { el.classList.remove("ph"); }
        L.pump();
      };
      img.onload = () => done(true); img.onerror = () => done(false); img.src = src;
    }
  };
  // Drops what's waiting and stops what's loading; those cells keep their placeholder.
  L.stop = () => { L.q.length = 0; L.live.forEach(j => { j.dead = true; j.img.onload = j.img.onerror = null; j.img.src = ""; }); L.live.clear(); L.busy = 0; };
  return L;
}
const PCT = thumbLoader(4), PHT = thumbLoader(4);
const thumbIO = new IntersectionObserver(ents => { ents.forEach(e => { if (e.isIntersecting) { thumbIO.unobserve(e.target); PCT.q.push(e.target); } }); PCT.pump(); }, { rootMargin: "200px" });
function watchThumbs(root) { $$(".thumb.ph[data-src],.rthumb.ph[data-src]", root).forEach(t => thumbIO.observe(t)); }

const P = [];
const paneTpl = $$(".pane", panesEl)[0].outerHTML;
$$(".pane", panesEl).forEach(x => x.remove());
let ROOTS = { drives: [], places: [] };
const sepOf = path => (/^[A-Za-z]:/.test(path) || path.includes("\\") ? "\\" : "/");
function child(path, name) { const s = sepOf(path); return path.endsWith(s) ? path + name : path + s + name; }
function placeFor(path) {
  const lp = path.toLowerCase(); let best = null;
  for (const pl of ROOTS.places) { const pp = pl.path.toLowerCase(); if ((lp === pp || lp.startsWith(pp + sepOf(path))) && (!best || pp.length > best.path.length)) best = pl; }
  return best;
}
function crumbsOf(path) {
  if (isArc(path)) {
    // Build 62: inside an archive the trail is the archive's folder, then the archive, then its folders.
    const { file, inner } = arcParts(path), c = crumbsOf(parentOf(file));
    c.push({ label: baseName(file), path: file + ARC_SEP }); let acc = "";
    inner.split("/").filter(Boolean).forEach(seg => { acc = acc ? acc + "/" + seg : seg; c.push({ label: seg, path: file + ARC_SEP + acc }); });
    return c;
  }
  const out = [{ label: "This PC", path: "" }];
  if (!path) return out;
  const pl = placeFor(path), s = sepOf(path);
  let base, rest;
  if (pl) { out.push({ label: pl.name, path: pl.path }); base = pl.path; rest = path.slice(pl.path.length); }
  else {
    const m = path.match(/^[A-Za-z]:\\?/) || (path.startsWith("/") ? ["/"] : null);
    base = m ? (m[0].endsWith(s) ? m[0] : m[0] + s) : ""; rest = path.slice(m ? m[0].length : 0);
    const d = ROOTS.drives.find(x => x.path.toLowerCase() === base.toLowerCase());
    out.push({ label: d ? d.name : base.replace(/\\$/, ""), path: base });
  }
  rest.split(/[\\/]/).filter(Boolean).forEach(seg => { base = child(base, seg); out.push({ label: seg, path: base }); });
  return out;
}
function crumbsHTML(path) {
  const c = crumbsOf(path);
  return c.map((n, i) => `<span style="color: #AEAEB2">›</span><span class="crumb" data-i="${i}" style="padding: 4px 10px; border-radius: 999px; ${i === c.length - 1 ? "background: rgba(0,0,0,.06); color: #1D1D1F" : "color: #6E6E73"}">${esc(n.label)}</span>`).join("");
}
// Long paths keep the current folder in view: the trail is scrolled to its end.
function setCrumbs(p, path) {
  p.crumbs.innerHTML = crumbsHTML(path);
  const end = () => { p.crumbs.scrollLeft = p.crumbs.scrollWidth; };
  end(); requestAnimationFrame(end);
}
function paneLabel(p) { const c = crumbsOf(p.path); return c[c.length - 1].label; }
function setupPane(el, kind, path) {
  const pin = $(".pin", el), bar = pin.firstElementChild, ibs = $$(".ib", bar);
  const p = { el, pin, kind, path, hist: [], items: [], view: [], crumbs: bar.children[2], search: $("input", pin), body: pin.lastElementChild, back: ibs[0], up: ibs[1], more: ibs[2], tab: null, seq: 0, scroll: {}, sort: { key: "name", desc: false }, cols: null, ocr: false };
  p.body.insertAdjacentHTML("beforebegin", RHEAD);
  // Build 61: a "Text in pictures" switch inside the search box; when it's on, search also reads the words in pictures.
  p.ocrBtn = document.createElement("button"); p.ocrBtn.type = "button"; p.ocrBtn.className = "ocrb";
  p.ocrBtn.title = "Also find words written inside pictures"; p.ocrBtn.innerHTML = `<i aria-hidden="true"></i>Text in pictures`;
  p.search.after(p.ocrBtn);
  p.ocrBtn.onclick = e => { e.preventDefault(); setOcr(p, !p.ocr); savePc(); if (p.search.value.trim()) paneSearch(p); };
  if (kind === "grid" && p.body.classList.contains("list")) toGrid(p, false);
  if (kind === "list" && p.body.classList.contains("grid")) toGrid(p, true);
  el._p = p;
  p.back.onclick = () => paneBack(p);
  p.up.onclick = () => { if (!p.path) { bump(p.up); return; } const c = crumbsOf(p.path); nav(p, c.length > 1 ? c[c.length - 2].path : "", -1, true); };
  p.more.onclick = e => { e.stopPropagation(); const r = p.more.getBoundingClientRect(); paneMenu(p, null, r.left, r.bottom + 4); };
  let st = 0;
  p.search.addEventListener("input", () => { clearTimeout(st); st = setTimeout(() => paneSearch(p), 280); });
  p.search.addEventListener("keydown", e => { if (e.key === "Escape") { p.search.value = ""; paneSearch(p); } });
  return p;
}
function setOcr(p, on) { p.ocr = !!on; p.ocrBtn.classList.toggle("on", p.ocr); p.ocrBtn.setAttribute("aria-pressed", p.ocr ? "true" : "false"); }
// Build 61: the grid's tiles per row. null keeps the automatic fit; 2 to 8 fixes the count (Ctrl + mouse wheel or the ⋯ menu).
const COLS_MIN = 2, COLS_MAX = 8;
function applyCols(p) {
  if (p.kind !== "grid") return;
  p.body.classList.toggle("cols", !!p.cols);
  if (p.cols) p.body.style.setProperty("--cols", p.cols); else p.body.style.removeProperty("--cols");
}
function colsNow(p) { return p.cols || Math.max(1, getComputedStyle(p.body).gridTemplateColumns.split(" ").filter(Boolean).length); }
function setCols(p, n) {
  const v = n === null ? null : Math.max(COLS_MIN, Math.min(COLS_MAX, n));
  if (v === p.cols) { if (v !== null) bump(p.body); return; }
  p.cols = v; applyCols(p); savePc();
}
// A pane shows its items as a list (rows) or as a grid (thumbnails). The two bodies have the design's own classes.
function toGrid(p, toList) {
  const nb = document.createElement("div");
  if (toList) { nb.className = "list scroll-y"; nb.setAttribute("style", "display: flex; flex-direction: column; gap: 2px; flex: 1; min-height: 0"); }
  else { nb.className = "grid scroll-y"; nb.setAttribute("style", "display: grid; grid-template-columns: repeat(3, minmax(0, 1fr)); gap: 10px; padding: 4px; flex: 1; min-height: 0; align-content: start"); }
  p.body.replaceWith(nb); p.body = nb; p.kind = toList ? "list" : "grid";
  applyCols(p);
}
function bump(b) { anim(b, [{ transform: "translateX(0)" }, { transform: "translateX(-3px)" }, { transform: "translateX(2px)" }, { transform: "none" }], 260); }
// Build 61: Sort by Name, Date modified, Size or Kind. Folders stay on top; ties fall back to the name.
const byName = (x, y) => x.name.localeCompare(y.name, undefined, { numeric: true, sensitivity: "base" });
const SORTS = { name: byName, date: (x, y) => (x.mtime || 0) - (y.mtime || 0), size: (x, y) => (x.size || 0) - (y.size || 0), kind: (x, y) => ext(x.name).localeCompare(ext(y.name)) };
function sortItems(a, s) {
  const f = SORTS[s && s.key] || byName, d = s && s.desc ? -1 : 1;
  return a.sort((x, y) => (y.dir - x.dir) || d * (f(x, y) || (f === byName ? 0 : byName(x, y))));
}
// Build 80 (NX080-04): one "Sort by" for This PC and the iPhone's files. A second click turns the order round;
// Date and Size start with the newest and largest.
const SORT_LABELS = { name: "Name", date: "Date modified", size: "Size", kind: "Kind" };
const nextSort = (s, key) => s.key === key ? { key, desc: !s.desc } : { key, desc: key === "date" || key === "size" };
function sortMenuHTML(s) {
  return '<hr><div class="mh">Sort by</div>' + Object.keys(SORT_LABELS).map(k => MB("sort-" + k, `<span class="ck">${s.key === k ? "✓" : ""}</span>${SORT_LABELS[k]}${s.key === k ? `<span class="dir">${s.desc ? "↓" : "↑"}</span>` : ""}`)).join("");
}
function setSort(p, key) {
  p.sort = nextSort(p.sort, key);
  const sel = new Set(selItems(p).map(i => i.path));
  if (p.path) sortItems(p.items, p.sort);
  renderBody(p, p.search.value.trim() && p.path ? sortItems(p.view.slice(), p.sort) : (p.search.value.trim() ? p.view : p.items));
  $$(".row,.thumb", p.body).forEach(n => { n.style.animation = "none"; if (sel.has(itemOf(p, n)?.path)) n.classList.add("sel"); });
  savePc();
}
function rootItems() {
  const pl = ROOTS.places.map(x => ({ name: x.name, path: x.path, dir: true, place: "Folder" }));
  const dr = ROOTS.drives.map(d => ({ name: d.name, path: d.path, dir: true, place: d.total ? `${fmtSize(d.free)} free of ${fmtSize(d.total)}` : "Drive" }));
  return pl.concat(dr);
}
function renderBody(p, items, emptyText) {
  p.anchor = undefined;
  p.view = items;
  if (!items.length) p.body.innerHTML = `<div class="empty">${esc(emptyText || "This folder is empty.")}</div>`;
  else p.body.innerHTML = items.map((it, i) => (p.kind === "list" ? rowHTML(it, i) : thumbHTML(it, i))).join("");
  // Build 67: list rows get small thumbnails too.
  $$(p.kind === "grid" ? ".thumb.ph" : ".rthumb.ph", p.body).forEach(t => { const it = p.view[+t.dataset.i]; t.dataset.src = `/_nx_ui/pc/thumb?path=${q(it.path)}&px=${p.kind === "grid" ? 256 : 96}`; });
  watchThumbs(p.body);
}
async function load(p, path = p.path, fade = Promise.resolve()) {
  const my = ++p.seq;
  p.loading = true;
  p.ocrBtn.classList.remove("busy");
  try {
    // Commit the returned folder and its listing together, after both awaits.
    const draft = {path, sort:p.sort, get seq() { return p.seq; }};
    const [ok] = await Promise.all([readListing(draft, my), fade.catch(() => {})]);
    if (!ok || p.seq !== my) return false;
    p.path = draft.path; p.items = draft.items;
    return true;
  } finally { if (my === p.seq) p.loading = false; }
}
async function readListing(p, my) {
  if (!p.path) { p.items = rootItems(); return true; }
  if (isArc(p.path)) {
    const { file, inner } = arcParts(p.path);
    try {
      const r = await arcList(file); if (my !== p.seq || !r) return false;
      const inn = inner && r.items.some(e => e.dir && e.inner === inner) ? inner : "";
      p.path = file + ARC_SEP + inn; p.items = sortItems(arcItemsAt(r, file, inn), p.sort); return true;
    } catch (e) { if (my === p.seq) fail(e, "Couldn't open the archive"); return false; }
  }
  try { const r = await api(`/_nx_ui/pc/list?path=${q(p.path)}`); if (my !== p.seq) return false; p.items = sortItems(r.items || [], p.sort); p.path = r.path || p.path; return true; }
  catch (e) { if (my === p.seq) fail(e); return false; }
}
async function nav(p, path, dir, push) {
  const old = p.path; p.scroll[old] = p.body.scrollTop;
  const fade = anim(p.body, [{ opacity: 1, transform: "none" }, { opacity: 0, transform: `translateX(${-14 * dir}px)` }], 120, { fill: "forwards" }).finished;
  const my = p.seq + 1;
  const ok = await load(p, path, fade);
  if (p.seq !== my) return;
  if (!ok) { p.body.getAnimations && p.body.getAnimations().forEach(a => a.cancel()); return; }
  if (!push && p.hist.at(-1) === path) p.hist.pop();
  if (push && old !== p.path) p.hist.push(old);
  p.search.value = ""; renderBody(p, p.items); p.body.scrollTop = p.scroll[p.path] || 0;
  setCrumbs(p, p.path); p.search.placeholder = "Search " + paneLabel(p);
  if (p.tab) p.tab.querySelector(".tl").textContent = paneLabel(p);
  p.body.getAnimations && p.body.getAnimations().forEach(a => a.cancel());
  anim(p.body, [{ opacity: 0, transform: `translateX(${14 * dir}px)` }, { opacity: 1, transform: "none" }], 240);
  placeTabInd(true); savePc(); ejectUnused(old);
}
async function refresh(p) {
  if (p.loading || !P.includes(p)) return;
  if (p.search.value.trim()) return paneSearch(p);
  const top = p.body.scrollTop, sel = new Set($$(".sel", p.body).map(n => p.view[+n.dataset.i]?.path));
  if (isArc(p.path)) ARC.delete(arcParts(p.path).file);
  if (!(await load(p))) return;
  renderBody(p, p.items); $$(".row,.thumb", p.body).forEach(n => { n.style.animation = "none"; if (sel.has(p.view[+n.dataset.i]?.path)) n.classList.add("sel"); });
  p.body.scrollTop = top;
}
function refreshPath(dir) { const d = String(dir || "").toLowerCase(); P.forEach(p => { if (p.path && (!d || p.path.toLowerCase() === d)) refresh(p); }); }
async function paneSearch(p) {
  if (p.loading) return;
  ++p.seq; p.ocrBtn.classList.remove("busy");
  const text = p.search.value.trim();
  if (!text) { renderBody(p, p.items); return; }
  if (isArc(p.path)) {
    // Build 62: searching inside an archive looks through all of it, folders included.
    const { file } = arcParts(p.path), r = ARC.get(file), t = text.toLowerCase();
    const found = (r ? r.items : []).filter(e => e.name.toLowerCase().includes(t)).map(e => { const it = arcItem(file, e), k = e.inner.lastIndexOf("/"); it.note = baseName(file) + (k > 0 ? "/" + e.inner.slice(0, k) : ""); return it; });
    renderBody(p, sortItems(found, p.sort), `Nothing in ${paneLabel(p)} matches “${text}”.`); return;
  }
  if (!p.path || text.length < 2) { const t = text.toLowerCase(); renderBody(p, p.items.filter(i => i.name.toLowerCase().includes(t)), `Nothing here matches “${text}”.`); return; }
  const my = p.seq, ocr = p.ocr;
  if (ocr) p.ocrBtn.classList.add("busy");
  try {
    const r = await api(`/_nx_ui/pc/search?path=${q(p.path)}&q=${q(text)}${ocr ? "&ocr=1" : ""}`);
    if (my !== p.seq || p.search.value.trim() !== text) return;
    renderBody(p, sortItems(r.items || [], p.sort), `Nothing in ${paneLabel(p)} matches “${text}”.`);
    if (r.ocr_error) toast("warn", r.ocr_error);
    else if (r.unread) toast("warn", `${r.unread} more pictures still to read. Search again to read them.`);
    else if (r.truncated) toast("warn", "Showing the first 500 matches.");
  } catch (e) { fail(e); }
  finally { if (my === p.seq) p.ocrBtn.classList.remove("busy"); }
}
function paneBack(p) { const h = p.hist.at(-1); if (h !== undefined) nav(p, h, -1, false); else bump(p.back); }
function itemOf(p, el) { return el && p.body.contains(el) ? p.view[+el.dataset.i] : null; }
function openItem(p, el) {
  const it = itemOf(p, el); if (!it) return;
  if (it.dir) { nav(p, it.open || it.path, 1, true); return; }
  // Build 62: archives open like a folder, and pictures, video, sound, PDF and text open in the viewer.
  // Build 67: ISO files open like a folder too, inside the app.
  if (isArchiveFile(it)) { nav(p, it.path + ARC_SEP, 1, true); return; }
  if (viewKind(it.name)) { openPcViewer(p, it); return; }
  openWithWindows(it);
}

/* drives: one card per drive, then the iPhone, in the design's cards */
const drivesEl = $("#drives", pcPage);
const drvTpl = $$(".drive", drivesEl).map(d => d.outerHTML);
drivesEl.innerHTML = "";
function renderDrives() {
  const tplFor = k => drvTpl[k === "removable" ? 2 : k === "network" ? 1 : 0];
  let h = ROOTS.drives.map((d, i) => {
    const used = d.total ? d.total - d.free : 0, pct = d.total ? Math.round(100 * used / d.total) : 0;
    const color = d.kind === "removable" ? "#34C759" : pct >= 85 ? "#FF9500" : "#007AFF";
    const box = document.createElement("div"); box.innerHTML = tplFor(d.kind); const c = box.firstElementChild;
    c.dataset.path = d.path; c.style.animationDelay = (0.06 * (i + 1)).toFixed(2) + "s"; c.setAttribute("role", "button"); c.tabIndex = 0;
    $("span", c).textContent = d.name;
    const bar = $(".bar", c); bar.style.width = pct + "%"; bar.style.backgroundColor = color;
    $(".meta", c).textContent = d.total ? `${fmtSize(used)} used of ${fmtSize(d.total)}` : "Not ready";
    c.dataset.free = d.total ? `${fmtSize(d.free)} free` : "Not ready"; c.title = $(".meta", c).textContent;
    return c.outerHTML;
  }).join("");
  const box = document.createElement("div"); box.innerHTML = drvTpl[3]; const ic = box.firstElementChild;
  ic.classList.add("iphone"); ic.style.animationDelay = (0.06 * (ROOTS.drives.length + 1)).toFixed(2) + "s"; ic.setAttribute("role", "button"); ic.tabIndex = 0;
  $(".meta", ic).textContent = CONN_T[visibleConnection()][1];
  drivesEl.innerHTML = h + ic.outerHTML;
}
/* Drives and places. They are asked for again when Home comes up, because the free space changes and a drive can come and go. */
let rootsNow = null, rootsSig = "";
function rootsLoad() {
  return rootsNow ||= (async () => {
    try {
      const r = await api("/_nx_ui/pc/roots"), sig = JSON.stringify(r);
      if (sig !== rootsSig) { rootsSig = sig; ROOTS = r; renderDrives(); homeDrivesDraw(); }
    } catch (e) { if (!rootsSig) { fail(e); renderDrives(); } }
    rootsNow = null;
  })();
}
drivesEl.addEventListener("click", e => {
  const c = e.target.closest(".drive"); if (!c) return;
  if (c.classList.contains("iphone")) { go("files"); return; }
  const p = commandPane();
  nav(p, c.dataset.path, 1, true);
});
drivesEl.addEventListener("keydown", e => { if ((e.key === "Enter" || e.key === " ") && e.target.closest(".drive")) { e.preventDefault(); e.target.closest(".drive").click(); } });

/* layout: each pane keeps its own fixed-width content (.pin), so nothing stretches */
let mode = "two", active = 0;
function layoutPanes(animate = true) {
  if (!P.length) return;
  const cw = panesEl.clientWidth, two = mode === "two", W2 = Math.floor((cw - 16) / 2);
  panesEl.classList.toggle("instant", !animate);
  P.forEach((p, i) => {
    const vis = two ? i < 2 : i === active;
    p.el.inert = !vis || !!p.closing;
    p.el.style.width = (vis ? (two ? W2 : cw) : 0) + "px";
    p.el.style.marginRight = (two && i === 0 ? 16 : 0) + "px";
    p.el.classList.toggle("hid", !vis); p.el.setAttribute("aria-hidden", !vis);
    if (vis) p.pin.style.width = (two ? W2 : cw) + "px";
    else if (!animate) p.pin.style.width = cw + "px";
    else setTimeout(() => { if (p.el.classList.contains("hid")) p.pin.style.width = (mode === "two" ? W2 : cw) + "px"; }, 380);
  });
  if (!animate) { panesEl.offsetWidth; panesEl.classList.remove("instant"); }
}
function renderTabs() {
  tabsEl.innerHTML = '<span class="tabind"></span>' + P.map((p, i) => `<button class="tab${i === active ? " on" : ""}" role="tab" aria-selected="${i === active}" data-i="${i}"><span class="tl">${esc(paneLabel(p))}</span>${i > 1 ? `<span class="tx" role="button" aria-label="Close tab">${SVG.x}</span>` : ""}</button>`).join("") + '<button class="addtab" aria-label="New tab">+</button>';
  $$(".tab", tabsEl).forEach((t, i) => P[i].tab = t);
}
function placeTabInd(animate = true) {
  const ind = $(".tabind", tabsEl), t = P[active] && P[active].tab; if (!ind || !t) return;
  if (!animate) ind.style.transition = "none";
  ind.style.width = t.offsetWidth + "px"; ind.style.transform = `translateX(${t.offsetLeft}px)`;
  if (!animate) { ind.offsetWidth; ind.style.transition = ""; }
}
function setMode(m, quiet) {
  if (m === mode) return; mode = m;
  $("#segPanes", pcPage).checked = m === "two"; $("#segTabs", pcPage).checked = m === "tabs";
  if (m === "two" && active > 1) active = 0;
  tabsEl.classList.toggle("on", m === "tabs");
  $$(".tab", tabsEl).forEach((t, i) => { t.classList.toggle("on", i === active); });
  layoutPanes(true); setTimeout(() => placeTabInd(false), 30);
  if (!quiet) { sfx("pane"); savePc(); }
}
function switchTab(i, quiet) {
  if (i === active && mode === "tabs") return; const dir = i > active ? 1 : -1; active = i;
  $$(".tab", tabsEl).forEach((t, j) => { t.classList.toggle("on", j === i); t.setAttribute("aria-selected", j === i); });
  placeTabInd(true); layoutPanes(false);
  anim(P[i].pin, [{ opacity: 0, transform: `translateX(${22 * dir}px)` }, { opacity: 1, transform: "none" }], 280);
  if (!quiet) { sfx("tabSwitch"); savePc(); }
}
function newPane(kind, path, opt) {
  const holder = document.createElement("div"); holder.innerHTML = paneTpl; const el = holder.firstElementChild;
  panesEl.appendChild(el); const p = setupPane(el, kind, path); P.push(p);
  if (opt) {
    if (opt.sort && SORTS[opt.sort.key]) p.sort = { key: opt.sort.key, desc: !!opt.sort.desc };
    if (Number.isInteger(opt.cols)) { p.cols = Math.max(COLS_MIN, Math.min(COLS_MAX, opt.cols)); applyCols(p); }
    setOcr(p, opt.ocr);
  }
  setCrumbs(p, path); p.search.placeholder = "Search " + paneLabel(p); p.body.innerHTML = "";
  return p;
}
async function addTab() {
  const docs = ROOTS.places.find(x => x.icon === "documents");
  const p = newPane("list", docs ? docs.path : ""); p.el.classList.remove("rise");
  await load(p); renderBody(p, p.items); setCrumbs(p, p.path);
  renderTabs(); P[P.length - 1].tab.classList.add("new"); layoutPanes(false); switchTab(P.length - 1, true); sfx("tabOpen"); savePc();
}
function closeTab(i) {
  const p = P[i]; if (!p || i < 2 || p.closing) return;
  p.closing = p.el.inert = true; ++p.seq; const t = p.tab; t.classList.add("closing"); sfx("tabClose");
  setTimeout(() => {
    const index = P.indexOf(p), current = P[active];
    if (index < 0) return;
    p.el.remove(); P.splice(index, 1);
    active = current === p ? Math.max(0, index - 1) : P.indexOf(current);
    if (p === lastPane) lastPane = null;
    renderTabs(); layoutPanes(false); placeTabInd(false); anim(P[active].pin, [{ opacity: 0, transform: "translateX(-22px)" }, { opacity: 1, transform: "none" }], 260); savePc(); }, 280);
}
tabsEl.addEventListener("click", e => {
  if (e.target.closest(".tx")) { closeTab(+e.target.closest(".tab").dataset.i); return; }
  if (e.target.closest(".addtab")) { addTab(); return; }
  const t = e.target.closest(".tab"); if (t) switchTab(+t.dataset.i);
});
$("#segPanes", pcPage).addEventListener("change", () => setMode("two"));
$("#segTabs", pcPage).addEventListener("change", () => setMode("tabs"));
function savePc() { if (!P.length) return; UIS.pc = { mode, active, panes: P.map(p => ({ path: isArc(p.path) ? parentOf(arcParts(p.path).file) : p.path, kind: p.kind, sort: p.sort, cols: p.cols, ocr: p.ocr })) }; persist(); }

/* selection, open, context menu, rename, delete, new folder, drag and drop */
let lastPane = null, menuEl = null;
let pcClipboard = null;
function commandPane() {
  const current = mode === "tabs" ? P[active] : P.slice(0, 2).includes(lastPane) ? lastPane : P[0];
  return current && current.el.isConnected && !current.el.inert ? current : null;
}
panesEl.addEventListener("focusin", e => {
  const pane = e.target.closest(".pane");
  if (pane && !pane.inert) lastPane = pane._p;
});
function selectEl(p, el, add) {
  if (!add) $$(".sel", p.body).forEach(n => n !== el && n.classList.remove("sel"));
  if (el) { el.classList.toggle("sel", add ? !el.classList.contains("sel") : true); anim(el, [{ transform: "scale(.985)" }, { transform: "none" }], 220, { easing: SPRING }); }
  sfx("sel");
}
function selItems(p) { return $$(".sel", p.body).map(n => itemOf(p, n)).filter(Boolean); }
panesEl.addEventListener("click", e => {
  const pane = e.target.closest(".pane"); if (!pane) return; const p = pane._p; lastPane = p;
  const c = e.target.closest(".crumb"); if (c) { const cs = crumbsOf(p.path), i = +c.dataset.i; if (i < cs.length - 1) nav(p, cs[i].path, -1, true); return; }
  if (boxJustEnded()) return;
  const it = e.target.closest(".row,.thumb");
  if (it && !e.target.closest("input")) {
    // Build 63: Shift selects a range, Ctrl adds or removes one, and with single click on, a
    // plain click opens.
    if (e.shiftKey && p.anchor !== undefined) { selectRange(p.body, ".row,.thumb", p.anchor, +it.dataset.i, e.ctrlKey || e.metaKey); sfx("sel"); return; }
    p.anchor = +it.dataset.i;
    if (A.click1 && !(e.ctrlKey || e.metaKey)) { selectEl(p, it, false); openItem(p, it); return; }
    selectEl(p, it, e.ctrlKey || e.metaKey);
  }
  else if (!it && e.target.closest(".list,.grid")) { $$(".sel", p.body).forEach(n => n.classList.remove("sel")); }
});
// Build 61: Ctrl + mouse wheel over a grid makes the tiles larger (wheel up) or smaller (wheel down).
let wheelAcc = 0;
panesEl.addEventListener("wheel", e => {
  if (!e.ctrlKey) return;
  const pane = e.target.closest(".pane"); if (!pane) return; e.preventDefault();
  const p = pane._p; if (p.kind !== "grid") return;
  wheelAcc += e.deltaY; if (Math.abs(wheelAcc) < 60) return;
  const step = wheelAcc > 0 ? 1 : -1; wheelAcc = 0; setCols(p, colsNow(p) + step);
}, { passive: false });
panesEl.addEventListener("dblclick", e => { if (A.click1) return; const r = e.target.closest(".row,.thumb"); const pane = e.target.closest(".pane"); if (r && pane && !e.target.closest("input")) openItem(pane._p, r); });
panesEl.addEventListener("contextmenu", e => {
  const pane = e.target.closest(".pane"); if (!pane || e.target.closest("input")) return; e.preventDefault(); const p = pane._p; lastPane = p;
  const it = e.target.closest(".row,.thumb"); if (it && !it.classList.contains("sel")) selectEl(p, it, false);
  paneMenu(p, it, e.clientX, e.clientY);
});
function closeMenu() { if (menuEl) { menuEl.remove(); menuEl = null; } }
document.addEventListener("pointerdown", e => { if (menuEl && !menuEl.contains(e.target)) closeMenu(); }, true);
document.addEventListener("keydown", e => { if (e.key === "Escape") closeMenu(); });
function otherPane(p) { const vis = P.filter(x => !x.el.classList.contains("hid") && x !== p); return vis[0] || P.find(x => x !== p); }
function placeMenu(m, cx, cy) {
  ws.appendChild(m); const W = ws.clientWidth, Hh = ws.clientHeight;
  const x = Math.max(8, Math.min(cx, W - m.offsetWidth - 8)), y = Math.max(8, Math.min(cy, Hh - m.offsetHeight - 8));
  m.style.left = x + "px"; m.style.top = y + "px"; menuEl = m; m.querySelector("button").focus();
  m.addEventListener("keydown", ev => { const bs = $$("button", m), i = bs.indexOf(document.activeElement); if (ev.key === "ArrowDown") { ev.preventDefault(); bs[(i + 1) % bs.length].focus(); } if (ev.key === "ArrowUp") { ev.preventDefault(); bs[(i - 1 + bs.length) % bs.length].focus(); } });
}
// `no`: why it can't be used now. Then it stands there in grey.
const MB = (id, label, cls = "", no = "") => `<button role="menuitem" data-a="${id}" class="${cls}"${no ? ` disabled title="${esc(no)}"` : ""}>${label}</button>`;
function paneMenu(p, el, cx, cy) {
  closeMenu();
  const m = document.createElement("div"); m.className = "menu"; m.setAttribute("role", "menu");
  const o = otherPane(p), on = realPath(o) ? paneLabel(o) : "", sel = el ? selItems(p) : [];
  const one = sel.length === 1 ? sel[0] : null, real = realPath(p), arc = isArc(p.path);
  let h = "";
  if (sel.length && arc) {
    if (one) h += MB("open", "Open");
    if (one && !one.dir && viewKind(one.name)) h += MB("openwin", "Open with Windows");
    if (on) h += MB("xto", `Extract to ${esc(on)}`);
    h += MB("xnext", "Extract next to the archive");
  } else if (sel.length) {
    if (one) h += MB("open", one.dir || isArchiveFile(one) || isIso(one) || viewKind(one.name) ? "Open" : "Open with Windows");
    if (one && !one.dir && viewKind(one.name)) h += MB("openwin", "Open with Windows");
    if (one && real) h += MB("reveal", "Show in File Explorer");
    if (on) h += MB("copy", `Copy to ${esc(on)}`) + MB("move", `Move to ${esc(on)}`);
    // It may be allowed meanwhile. Then the next menu has it.
    if (!fiMay("add") && phoneOk()) listingRead("/_nx_usb/roots").then(fiLevel, () => {});
    if (conn === "wifi" || conn === "usb") h += MB("send", "Send to iPhone", "", fiNo("add"));
    if (real) h += MB("zip", "Compress to ZIP");
    if (one && isArchiveFile(one)) h += MB("xhere", "Extract here") + (on ? MB("xother", `Extract to ${esc(on)}`) : "");
    if (one && real) h += MB("rename", "Rename");
    if (one && one.dir && real) h += pinned(one.path) ? MB("unpin", "Remove from Home") : MB("pin", "Pin to Home");
    if (one) h += MB("info", "Properties");
    if (real) h += '<hr>' + MB("delete", "Delete", "danger");
  } else {
    if (real) h += MB("newf", "New folder");
    h += MB("view", p.kind === "list" ? "View as grid" : "View as list");
    if (p.kind === "grid") {
      h += '<hr><div class="mh">Grid size</div>' + MB("glarge", "Larger tiles") + MB("gsmall", "Smaller tiles");
      if (p.cols) h += MB("gfit", "Fit to width");
    }
    if (real || arc) h += sortMenuHTML(p.sort);
    if (arc) h += "<hr>" + MB("xall", "Extract all here") + (on ? MB("xallto", `Extract all to ${esc(on)}`) : "");
    if (real) h += '<hr><div class="mh">Tools</div>' + (on && o.path.toLowerCase() !== p.path.toLowerCase() ? MB("cmp", `Compare with ${esc(on)}`) : "") + MB("dupes", "Find duplicate files");
    if (isoOf(p)) h += "<hr>" + MB("eject", "Eject ISO");
    h += "<hr>" + MB("refresh", "Refresh");
    if (real) h += MB("reveal-here", "Open in File Explorer");
  }
  m.innerHTML = h; const wr = ws.getBoundingClientRect(); placeMenu(m, cx - wr.left, cy - wr.top);
  m.addEventListener("click", ev => {
    const a = ev.target.closest("button")?.dataset.a; if (!a) return; closeMenu();
    if (a === "open") openItem(p, el);
    if (a === "openwin") openWithWindows(one);
    if (a === "xto") extractSelected(p, sel, o.path);
    if (a === "xnext") extractSelected(p, sel, "");
    if (a === "xhere") extractArc(one.path, {}, p.path);
    if (a === "xother") extractArc(one.path, { dest: o.path }, o.path);
    if (a === "xall") extractArc(arcParts(p.path).file, {}, parentOf(arcParts(p.path).file));
    if (a === "xallto") extractArc(arcParts(p.path).file, { dest: o.path }, o.path);
    if (a === "cmp") compareFolders(p, o);
    if (a === "dupes") findDuplicates(p);
    if (a === "eject") ejectIso(p);
    if (a === "reveal") api("/_nx_ui/pc/open", { method: "POST", json: { path: one.path, reveal: true } }).catch(e => fail(e));
    if (a === "reveal-here") api("/_nx_ui/pc/open", { method: "POST", json: { path: p.path } }).catch(e => fail(e));
    if (a === "copy" || a === "move") fileOp(a, p, sel, o);
    if (a === "send") sendToIphone(sel.map(i => i.path));
    if (a === "zip") zipItems(p, sel);
    if (a === "rename") rename(p, $(".sel", p.body));
    if (a === "pin" || a === "unpin") pinSet(one.path, a === "pin");
    if (a === "info") showInfo(one);
    if (a === "delete") del(p, sel, ev.shiftKey);
    if (a === "newf") newFolder(p);
    if (a === "view") setView(p, p.kind === "grid");
    if (a === "refresh") refresh(p);
    if (a === "glarge") setCols(p, colsNow(p) - 1);
    if (a === "gsmall") setCols(p, colsNow(p) + 1);
    if (a === "gfit") setCols(p, null);
    if (a.startsWith("sort-")) setSort(p, a.slice(5));
  });
}
function rename(p, el) {
  const it = itemOf(p, el); if (!it || !realPath(p)) return;
  if (p.kind !== "list") { setView(p, true, true); requestAnimationFrame(() => { const r = $(`.row[data-i="${p.view.indexOf(it)}"]`, p.body); if (r) { r.classList.add("sel"); rename(p, r); } }); return; }
  const nm = el.children[1].firstElementChild, old = it.name; const inp = document.createElement("input"); inp.className = "ren"; inp.value = old; inp.setAttribute("aria-label", "New name");
  nm.textContent = ""; nm.appendChild(inp); inp.focus(); const dot = it.dir ? -1 : old.lastIndexOf("."); inp.setSelectionRange(0, dot > 0 ? dot : old.length);
  let done = false;
  const fin = async ok => {
    if (done) return; done = true; const v = inp.value.trim(); nm.textContent = ok && v ? v : old;
    if (!(ok && v && v !== old)) return;
    try { await api("/_nx_ui/pc/rename", { method: "POST", json: { path: it.path, name: v } }); sfx("fRename"); anim(nm, [{ opacity: 0.3 }, { opacity: 1 }], 220); await refresh(p); refreshOthers(p); }
    catch (e) { nm.textContent = old; fail(e, "Couldn't rename"); }
  };
  inp.addEventListener("keydown", e => { e.stopPropagation(); if (e.key === "Enter") fin(true); if (e.key === "Escape") fin(false); });
  inp.addEventListener("blur", () => fin(true));
}
function refreshOthers(p) { P.forEach(x => { if (x !== p && x.path && x.path.toLowerCase() === p.path.toLowerCase()) refresh(x); }); }
async function del(p, items, permanent) {
  items = items.filter(Boolean); if (!items.length || !realPath(p)) return;
  const n = items.length === 1 ? `“${items[0].name}”` : `${items.length} items`;
  const view = p.view;
  const ok = await confirmDlg(`Delete ${n}?`, permanent ? "It's deleted for good. You can't restore it." : "It goes to the Recycle Bin, so you can restore it later.", "Delete");
  if (!ok || view !== p.view || p.el.inert || !realPath(p)) return;
  try {
    const drop = done => {
      const paths = new Set(done.gone.map(i => i.path));
      $$(".row,.thumb", p.body).filter(n => paths.has(itemOf(p, n)?.path)).forEach(removeItem);
      if (paths.size) sfx("fDelete");
      if (done.unclear.length) { refresh(p); refreshOthers(p); } else setTimeout(() => { refresh(p); refreshOthers(p); }, 340);
    };
    const first = await pcDelete(items, { permanent: !!permanent });
    drop(first);
    // Build 84: what the Recycle Bin can't take, the window asks about once, as every file explorer does.
    const refused = permanent ? [] : first.stayed.filter(binCantTake);
    const told = [...first.stayed.filter(i => !refused.includes(i)), ...first.unclear];
    if (refused.length && await confirmDlg(...forGoodQuestion(refused), "Delete for good", "Cancel", true)) {
      const second = await pcDelete(refused, { permanent: true });
      drop(second); told.push(...second.stayed, ...second.unclear);
    }
    await sayWhatStayed(told, "deleted");
  } catch (e) { fail(e, "Couldn't delete"); refresh(p); }
}
// Build 84: one answer for each thing. Only what is really gone leaves the list, and what has stayed is named.
async function pcDelete(items, { permanent, twins }) {
  const end = permanent ? () => {} : toastWhile("Moving to the Recycle Bin. Leave the PC on.");
  const out = { gone: [], stayed: [], unclear: [] };
  try {
    // A few hundred at a time: a request of the window holds at most 1 MB.
    for (let at = 0; at < items.length; at += 300) {
      const some = items.slice(at, at + 300);
      const json = { paths: some.map(i => i.path), permanent };
      if (twins) json.twins = Object.fromEntries(some.map(i => [i.path, twins[i.path]]));
      let r;
      // What was asked last may have happened, and nothing more is sent.
      try { r = await api("/_nx_ui/pc/delete", { method: "POST", json }); }
      catch (e) { if (!at) throw e; items.slice(at).forEach(i => out.unclear.push({ path: i.path, name: i.name })); break; }
      some.forEach((it, i) => {
        const a = r.items?.[i], known = a?.path === it.path ? a.result : "";
        (known === "in_bin" || (known === "deleted" && permanent) ? out.gone : known === "stayed" ? out.stayed : out.unclear).push({ path: it.path, name: it.name, why: known ? a.reason : undefined });
      });
    }
  } finally { end(); }
  out.unclear.forEach(i => i.unsure = true);
  return out;
}
const binCantTake = i => i.why === "too_large_or_off" || i.why === "no_bin";
function forGoodQuestion(items) {
  const n = items[0].name;
  return items.length > 1 ? [`${items.length} items can't go to the Recycle Bin`, "Delete them for good? You can't restore them."]
    : [items[0].why === "no_bin" ? `There is no Recycle Bin for “${n}”` : `“${n}” doesn't fit into the Recycle Bin`, "Delete it for good? You can't restore it."];
}
const STAYED_WHY = {
  too_large_or_off: "It doesn't fit into the Recycle Bin.", no_bin: "There is no Recycle Bin on its drive.", in_use: "It is open in a program.",
  path_too_long: "Its path is too long.", twin_gone: "It's no longer the same as a copy that stays. Look for duplicates again.", closing: "The Companion is closing.", other: "Windows couldn't do it.",
};
async function sayWhatStayed(items, done) {
  if (!items.length) return;
  sfx("error");
  const stayed = i => STAYED_WHY[i.why] || STAYED_WHY.other, one = items[0];
  const line = i => i.unsure ? `${i.why ? stayed(i) + " " : ""}It isn't clear what is left of it. Its folder shows what is there now.` : stayed(i);
  if (items.length === 1) return confirmDlg(one.unsure ? `“${one.name}” may not be ${done}` : `“${one.name}” wasn't ${done}`, line(one), "OK", null);
  const more = items.length - 8;
  return confirmDlg(items.some(i => i.unsure) ? `Not everything was ${done}` : `${items.length} items weren't ${done}`,
    items.slice(0, 8).map(i => `“${i.name}”: ${line(i)}`).join("\n") + (more > 0 ? `\nAnd ${more} more.` : ""), "OK", null);
}
function removeItem(it) {
  if (it.classList.contains("row")) { it.style.height = it.offsetHeight + "px"; it.offsetWidth; it.classList.add("gone"); setTimeout(() => it.remove(), 320); }
  else { anim(it, [{ opacity: 1, transform: "none" }, { opacity: 0, transform: "scale(.8)" }], 220, { fill: "forwards" }).finished.then(() => it.remove()); }
}
async function newFolder(p) {
  if (!realPath(p)) return;
  try {
    const r = await api("/_nx_ui/pc/mkdir", { method: "POST", json: { path: p.path, name: "New folder" } });
    sfx("fFolder"); if (p.kind !== "list") setView(p, true, true);
    if (p.search.value) p.search.value = "";
    await load(p); renderBody(p, p.items); $$(".row", p.body).forEach(n => n.style.animation = "none");
    const i = p.view.findIndex(x => x.path === r.path); const row = $(`.row[data-i="${i}"]`, p.body);
    if (row) { row.classList.add("add", "sel"); row.style.animation = ""; row.scrollIntoView({ block: "nearest" }); setTimeout(() => rename(p, row), 200); }
    refreshOthers(p);
  } catch (e) { fail(e, "Couldn't create the folder"); }
}
function setView(p, list, quiet) {
  if ((p.kind === "list") === list) return;
  const sel = new Set(selItems(p).map(i => i.path));
  toGrid(p, list); renderBody(p, p.view);
  $$(".row,.thumb", p.body).forEach(n => { if (sel.has(itemOf(p, n)?.path)) n.classList.add("sel"); });
  anim(p.body, [{ opacity: 0, transform: "scale(.985)" }, { opacity: 1, transform: "none" }], 260);
  if (!quiet) sfx("pane"); savePc();
}
async function showInfo(it) {
  if (!it) return;
  let i; try { i = await api(`/_nx_ui/pc/info?path=${q(it.path)}`); } catch (e) { fail(e); return; }
  const lines = [i.dir ? `${fmtSize(i.size)} in ${i.files} files and ${i.folders} folders${i.complete === false ? " (too many to count them all)" : ""}` : fmtSize(i.size), `Modified ${fmtDate(i.mtime)}`, `Created ${fmtDate(i.created)}`, `In ${i.location}`];
  const want = await confirmDlg(it.name, lines.join("\n"), i.dir ? "Close" : "Checksums", i.dir ? null : "Close");
  if (!want || i.dir) return;
  try { const h = await api(`/_nx_ui/pc/hash?path=${q(it.path)}`); await confirmDlg(it.name, `SHA-256\n${h.sha256}\n\nMD5\n${h.md5}`, "Close", null); } catch (e) { fail(e); }
}

/* operations run in the engine; the bar and Home show them, and sounds play when the engine says how they ended */
async function fileOp(kind, src, items, dst) {
  items = items.filter(Boolean); if (!items.length || !realPath(dst)) return;
  if (isArc(src.path)) { extractSelected(src, items, dst.path); return; }
  const id = await startJob("/_nx_ui/pc/transfer", { op: kind, sources: items.map(i => i.path), dest: dst.path }, kind === "copy" ? "Couldn't copy" : "Couldn't move");
  if (id) onJobEnd(id).then(() => { refresh(dst); if (kind === "move") refresh(src); });
}
async function zipItems(p, items) {
  if (!items.length || !realPath(p)) return;
  const n = items[0].name, d = items[0].dir ? -1 : n.lastIndexOf(".");
  const id = await startJob("/_nx_ui/pc/zip", { sources: items.map(i => i.path), dest: child(p.path, (d > 0 ? n.slice(0, d) : n) + ".zip") }, "Couldn't make the ZIP");
  if (id) onJobEnd(id).then(() => refreshPath(p.path));
}
/* drag and drop: between panes, and files dropped from File Explorer */
let dragData = null;
panesEl.addEventListener("dragstart", e => {
  const it = e.target.closest(".row,.thumb"), pane = e.target.closest(".pane"); if (!it || !pane) return;
  const p = pane._p; if (!it.classList.contains("sel")) selectEl(p, it, false);
  dragData = { p, items: selItems(p) }; e.dataTransfer.effectAllowed = "copyMove"; e.dataTransfer.setData("text/plain", dragData.items.map(i => i.name).join("\n"));
  $$(".sel", p.body).forEach(n => n.style.opacity = ".5");
});
panesEl.addEventListener("dragend", () => { if (dragData) $$(".sel", dragData.p.body).forEach(n => n.style.opacity = ""); dragData = null; $$(".pane.drop", panesEl).forEach(x => x.classList.remove("drop")); });
const external = e => !dragData && e.dataTransfer && [...e.dataTransfer.types].includes("Files");
panesEl.addEventListener("dragover", e => {
  const pane = e.target.closest(".pane"); if (!pane || !realPath(pane._p)) return;
  if (!external(e) && (!dragData || pane._p === dragData.p)) return;
  e.preventDefault(); e.dataTransfer.dropEffect = external(e) ? "copy" : e.shiftKey ? "move" : "copy"; $$(".pane", panesEl).forEach(x => x.classList.toggle("drop", x === pane));
});
panesEl.addEventListener("dragleave", e => { const pane = e.target.closest(".pane"); if (pane && !pane.contains(e.relatedTarget)) pane.classList.remove("drop"); });
panesEl.addEventListener("drop", e => {
  const pane = e.target.closest(".pane"); if (!pane) return; e.preventDefault(); pane.classList.remove("drop");
  if (external(e)) { dropFiles(pane._p, [...e.dataTransfer.files]); return; }
  if (!dragData) return; const d = dragData; fileOp(e.shiftKey ? "move" : "copy", d.p, d.items, pane._p);
});
async function dropFiles(p, files) {
  if (!files.length || !realPath(p)) return;
  let n = 0;
  toast("ok", files.length === 1 ? `Copying “${files[0].name}” to ${paneLabel(p)}…` : `Copying ${files.length} files to ${paneLabel(p)}…`);
  for (const f of files) {
    try { await api(`/_nx_ui/pc/write?dir=${q(p.path)}&name=${q(f.name)}`, { method: "PUT", body: f, type: "application/octet-stream" }); n++; }
    catch (e) { fail(e, `Couldn't copy “${f.name}”`); }
  }
  if (n) { sfx(n === 1 ? "fCopy" : "fDone"); toast("ok", n === 1 ? `Copied “${files[0].name}”` : `Copied ${n} files to ${paneLabel(p)}`); refresh(p); refreshOthers(p); }
}
// Nothing dropped outside a pane opens as a page.
document.addEventListener("dragover", e => { if (!e.defaultPrevented) e.preventDefault(); });
document.addEventListener("drop", e => { if (!e.defaultPrevented) e.preventDefault(); });

/* keyboard */
document.addEventListener("keydown", e => {
  if (!e.target.closest) return;
  if (cur !== "thispc" || e.target.closest("input,select,textarea") || !scrim.hidden || !askEl.hidden || menuEl || !pcv.hidden || !toolEl.hidden || !pwEl.hidden) return;
  if (e.defaultPrevented || e.isComposing || e.target.isContentEditable || e.target.closest("button,[role=button]") && e.key === "Enter") return;
  const p = commandPane(); if (!p || p.loading) return;
  const sel = $$(".sel", p.body);
  if ((e.ctrlKey || e.metaKey) && !e.altKey && !e.shiftKey) {
    if (e.key.toLowerCase() === "c") {
      e.preventDefault();
      pcClipboard = realPath(p) && sel.length ? {path:p.path, items:selItems(p)} : null;
      return;
    }
    if (e.key.toLowerCase() === "v" && pcClipboard && realPath(p) && !p.search.value.trim()) {
      e.preventDefault(); fileOp("copy", pcClipboard, pcClipboard.items, p); return;
    }
  }
  if (e.key === "Delete" && sel.length) { e.preventDefault(); del(p, selItems(p), e.shiftKey); }
  else if (e.key === "F2" && sel[0]) { e.preventDefault(); rename(p, sel[0]); }
  else if (e.key === "Enter" && sel[0]) { e.preventDefault(); openItem(p, sel[0]); }
  else if (e.key === "Backspace") { e.preventDefault(); paneBack(p); }
  else if (e.key === "F5") { e.preventDefault(); refresh(p); }
  else if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === "a") { e.preventDefault(); $$(".row,.thumb", p.body).forEach(n => n.classList.add("sel")); sfx("sel"); }
  else if (e.key === "ArrowDown" || e.key === "ArrowUp") {
    e.preventDefault(); const all = $$(".row,.thumb", p.body); if (!all.length) return;
    const i = sel.length ? all.indexOf(sel[sel.length - 1]) : -1; const n = all[Math.max(0, Math.min(all.length - 1, i + (e.key === "ArrowDown" ? 1 : -1)))];
    selectEl(p, n, false); n.scrollIntoView({ block: "nearest" });
  }
  else if (e.key === "Tab" && mode === "two" && !e.shiftKey && !e.ctrlKey) { /* normal focus movement */ }
});

/* start: drives and places, then the two panes the way you left them */
async function startPc() {
  await rootsLoad();
  const s = UIS.pc || {};
  const pics = ROOTS.places.find(x => x.icon === "pictures"), docs = ROOTS.places.find(x => x.icon === "documents");
  const saved = Array.isArray(s.panes) && s.panes.length >= 2 ? s.panes.slice(0, 8) : [{ path: docs ? docs.path : "", kind: "list" }, { path: pics ? pics.path : "", kind: "grid" }];
  saved.forEach((x, i) => { const p = newPane(x.kind === "grid" ? "grid" : "list", x.path || "", x); if (i > 1) p.el.classList.remove("rise"); });
  $$(".pane", panesEl).forEach((el, i) => el.style.animationDelay = i < 2 ? (0.3 + 0.06 * i) + "s" : "0s");
  await Promise.all(P.map(async p => { if (!(await load(p))) { p.path = ""; await load(p); } renderBody(p, p.items); setCrumbs(p, p.path); p.search.placeholder = "Search " + paneLabel(p); }));
  active = Math.min(+s.active || 0, P.length - 1);
  renderTabs(); if (s.mode === "tabs") setMode("tabs", true);
  layoutPanes(false); placeTabInd(false);
}


/* ================= PHOTOS (from the iPhone) ================= */
const phPage = pages.photos;
const phAlbum = $("#phAlbum"), phKind = $("#phKind"), phSearch = $("#phSearch"), phSel = $("#phSel"), phZip = $("#phZip"), phSave = $("#phSave");
const phScroll = $("#phScroll"), phGrid = $("#phGrid"), phEmpty = $("#phEmpty");
const PH = { items: [], offset: 0, more: false, loading: false, seq: 0, sel: new Set(), albums: [], ctrl: null };
const KIND_Q = { all: "all", photos: "photo", videos: "video" };
const phoneLinked = () => conn === "wifi" || conn === "usb";
const phoneOk = () => phoneLinked() && !listingRetry && !needsReadiness;
function durText(s) { s = Math.round(+s || 0); const m = Math.floor(s / 60), x = s % 60; return m >= 60 ? `${Math.floor(m / 60)}:${String(m % 60).padStart(2, "0")}:${String(x).padStart(2, "0")}` : `${m}:${String(x).padStart(2, "0")}`; }
function phoneFail(e, what) { if (e && e.status === 401) { if (ST) { deniedBrowse = ST.browse_id; ST.pin_set = false; } setConn("lock"); return; } fail(e, what); }

// Only the four GET listing entry points below supply a continuation. Keep
// one visible request, bound to the original grant, view and folder revision.
// The existing status loop drives retries, with no background timer or write queue.
let listingRetry = null;
async function listingRead(path, signal, timeout = 30000) {
  const deadline = AbortSignal.timeout(timeout);
  try {
    return await api(phone(path), { signal: signal ? AbortSignal.any([signal, deadline]) : deadline });
  } catch (e) {
    if (signal?.aborted) throw e;
    // A wire conflict on a bound listing means the session changed. The
    // separate folder-scope check runs after a successful response in fiLoad.
    if (e.status === 409 && ST?.browse_id) throw new ApiError(0, "The iPhone session changed.");
    if (deadline.aborted || e instanceof TypeError || e instanceof SyntaxError)
      throw new ApiError(0, "The iPhone reply was interrupted.");
    throw e;
  }
}
function clearListingRetry(page, verified = false) {
  if (!listingRetry || (page && listingRetry.page !== page)) return;
  const pending = listingRetry;
  pending.button.remove();
  listingRetry = null;
  if (!phoneLinked()) return;
  // Removing a button or abandoning a page says nothing about browsing readiness.
  // Only a successful, current listing or a fresh bound roots GET can clear the outage.
  needsReadiness = !(verified && pending.busy && cur === pending.page && ST?.pin_set &&
    ST.browse_reachable !== false && ST.browse_id === pending.binding && pending.epoch === FI.epoch);
  if (!needsReadiness) displayConn(conn, conn);
  lockPanels();
}
function listingFailed(page, e, current, read) {
  if (cur !== page || document.hidden || !ST?.browse_id || !phoneLinked() ||
      ![0, 408, 502, 503, 504].includes(e.status) || !current()) return false;
  const attempt = (listingRetry?.attempt || 0) + 1;
  const button = listingRetry?.button || document.createElement("button");
  button.className = "btn sm"; button.dataset.listRetry = ""; button.disabled = false;
  button.textContent = page === "files" ? "Retry folder" : "Retry photos";
  const due = Date.now() + (attempt === 1 ? 0 : Math.min(12000, 1500 * 2 ** Math.min(3, attempt - 2)));
  listingRetry = { page, button, attempt, due, binding: ST.browse_id, epoch: FI.epoch, current, read };
  button.onclick = () => { if (listingRetry?.button === button) retryListing(); };
  $("[data-lock]", pages[page]).appendChild(button);
  displayConn("warn", conn); lockPanels();
  return true;
}
async function retryListing() {
  const pending = listingRetry;
  if (!pending || pending.busy || document.hidden || ST?.browse_reachable === false) return;
  if (cur !== pending.page || !phoneLinked() || !ST?.pin_set || pending.binding !== ST.browse_id ||
      pending.epoch !== FI.epoch || !pending.current()) { clearListingRetry(); return; }
  pending.busy = pending.button.disabled = true;
  try { await pending.read(); }
  finally { if (listingRetry === pending) clearListingRetry(); }
}

// Cells keep a fixed size from the start, so the grid never jumps while pictures arrive.
const phIO = new IntersectionObserver(ents => { ents.forEach(e => { if (e.isIntersecting) { phIO.unobserve(e.target); PHT.q.push(e.target); } }); PHT.pump(); }, { root: phScroll, rootMargin: "300px" });
// Build 63: leaving Photos stops its picture loads; coming back picks up the cells still waiting.
function stopPhotoLoads() { PHT.stop(); }
function resumePhotoLoads() { if (PH.more && PH.items.length && phScroll.scrollHeight <= phScroll.scrollTop + phScroll.clientHeight + 600) loadPhotos(false); $$(".thumb.ph[data-src]", phGrid).forEach(t => phIO.observe(t)); }
const phEnd = document.createElement("div"); phEnd.style.height = "1px"; phScroll.appendChild(phEnd);
const endIO = new IntersectionObserver(ents => { if (ents.some(e => e.isIntersecting)) loadPhotos(false); }, { root: phScroll, rootMargin: "600px" });
endIO.observe(phEnd);
function cellHTML(it, i) {
  return `<div class="thumb ph" data-i="${i}" data-src="${phone(`/_nx_usb/photos/thumb?id=${q(it.id)}&size=320`)}" title="${esc(it.name)}" role="button" tabindex="-1">${it.is_video ? `<span class="vd">${durText(it.duration)}</span>` : ""}</div>`;
}
async function loadAlbums(retried) {
  if (!retried) clearListingRetry("photos");
  const epoch = FI.epoch, seq = PH.seq;
  try {
    const r = await listingRead("/_nx_usb/photos/albums");
    if (epoch !== FI.epoch || seq !== PH.seq || !phoneLinked()) return false;
    PH.albums = r.albums || [];
    const keep = phAlbum.value || (UIS.photos && UIS.photos.album) || "all";
    phAlbum.innerHTML = PH.albums.map(a => `<option value="${esc(a.id)}">${esc(a.title)}${a.count != null ? ` (${a.count})` : ""}</option>`).join("") || '<option value="all">All photos</option>';
    phAlbum.value = PH.albums.some(a => a.id === keep) ? keep : (PH.albums[0] ? PH.albums[0].id : "all");
    if (UIS.photos && UIS.photos.album !== phAlbum.value) delete UIS.photos;
    return true;
  } catch (e) {
    if (epoch === FI.epoch && seq === PH.seq &&
        !listingFailed("photos", e, () => seq === PH.seq, () => startPhotos(true))) phoneFail(e, "Couldn't load your albums");
    return false;
  }
}
async function loadPhotos(reset, retried = false) {
  if (!phoneLinked() || (!retried && (listingRetry || needsReadiness))) return;
  if (reset) {
    if (vItem) closeViewer();
    if (PH.ctrl) PH.ctrl.abort(); PH.seq++; phLast = -1; PH.items = []; PH.offset = 0; PH.more = true; PH.loading = false; PH.sel.clear();
    PHT.stop(); phGrid.innerHTML = ""; phEmpty.hidden = true; phScroll.scrollTop = 0; phSelUI();
  }
  if (!reset && cur !== "photos") return;
  if (PH.loading) return PH.page;
  if (!PH.more) return;
  if (!retried) clearListingRetry("photos");
  const album = phAlbum.value, kind = phKind.value, search = phSearch.value, offset = PH.offset;
  let finishPage;
  PH.page = new Promise(resolve => { finishPage = resolve; });
  PH.loading = true; const my = PH.seq; PH.ctrl = new AbortController();
  const url = `/_nx_usb/photos/items?album=${q(phAlbum.value || "all")}&offset=${PH.offset}&limit=120&kind=${KIND_Q[phKind.value] || "all"}&q=${q(phSearch.value.trim())}`;
  // Placeholders first, in the final layout.
  const holders = document.createElement("div"); holders.style.display = "contents";
  if (reset) { holders.innerHTML = '<div class="thumb ph"></div>'.repeat(24); phGrid.appendChild(holders); }
  try {
    const r = await listingRead(url, PH.ctrl.signal);
    if (my !== PH.seq) return;
    if (!Array.isArray(r.items)) throw new ApiError(0, "Incomplete photo list.");
    holders.remove();
    const items = r.items, base = PH.items.length;
    PH.items.push(...items); PH.offset += items.length; PH.more = !!r.has_more && items.length > 0;
    if (retried) clearListingRetry("photos", true);
    phGrid.insertAdjacentHTML("beforeend", items.map((it, i) => cellHTML(it, base + i)).join(""));
    $$(".thumb.ph[data-src]", phGrid).forEach(t => { if (!t._w) { t._w = 1; phIO.observe(t); } });
    if (!PH.items.length) { phEmpty.hidden = false; phEmpty.textContent = phSearch.value.trim() ? `No photos match “${phSearch.value.trim()}”.` : "This album is empty."; }
  } catch (e) {
    holders.remove();
    if (my === PH.seq) {
      PH.more = false;
      const current = () => my === PH.seq && offset === PH.offset && album === phAlbum.value &&
        kind === phKind.value && search === phSearch.value;
      if (!listingFailed("photos", e, current, () => { PH.more = true; return loadPhotos(false, true); }))
        phoneFail(e, "Couldn't load photos");
    }
  }
  finally { if (my === PH.seq) PH.loading = false; finishPage(); }
  // A tall window may need a second page straight away.
  if (my === PH.seq && PH.more && phScroll.scrollHeight <= phScroll.clientHeight + 600) loadPhotos(false);
}
function phSelUI() {
  const n = PH.sel.size;
  phSel.textContent = n ? (n === 1 ? "1 selected" : `${n} selected`) : "";
  phSave.disabled = phZip.disabled = !n || !phoneOk();
}
function phToggle(el, add) {
  const i = +el.dataset.i; if (Number.isNaN(i)) return;
  if (!add) { $$(".thumb.sel", phGrid).forEach(n => { if (n !== el) n.classList.remove("sel"); }); PH.sel.clear(); }
  if (PH.sel.has(i) && add) { PH.sel.delete(i); el.classList.remove("sel"); } else { PH.sel.add(i); el.classList.add("sel"); }
  anim(el, [{ transform: "scale(.96)" }, { transform: "none" }], 240, { easing: SPRING }); sfx("sel"); phSelUI();
}
let phLast = -1;
phGrid.addEventListener("click", e => {
  if (boxJustEnded()) return;
  const el = e.target.closest(".thumb[data-i]"); if (!el) return;
  const i = +el.dataset.i;
  if (e.shiftKey && phLast >= 0) {
    const [a, b] = [Math.min(phLast, i), Math.max(phLast, i)];
    for (let k = a; k <= b; k++) { PH.sel.add(k); const n = $(`.thumb[data-i="${k}"]`, phGrid); if (n) n.classList.add("sel"); }
    sfx("sel"); phSelUI(); return;
  }
  if (A.click1 && !(e.ctrlKey || e.metaKey)) { phLast = i; openViewer(PH.items[i]); return; }
  phToggle(el, e.ctrlKey || e.metaKey); phLast = i;
});
phGrid.addEventListener("dblclick", e => { if (A.click1) return; const el = e.target.closest(".thumb[data-i]"); if (el) openViewer(PH.items[+el.dataset.i]); });
phGrid.addEventListener("keydown", e => { if (e.key === "Enter") { const el = e.target.closest(".thumb[data-i]"); if (el) openViewer(PH.items[+el.dataset.i]); } });
document.addEventListener("keydown", e => {
  if (!e.target.closest) return;
  if (cur !== "photos" || e.target.closest("input,select,textarea") || !viewer.hidden) return;
  if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === "a") { e.preventDefault(); PH.items.forEach((_, i) => PH.sel.add(i)); $$(".thumb[data-i]", phGrid).forEach(n => n.classList.add("sel")); sfx("sel"); phSelUI(); }
  if (e.key === "Escape" && PH.sel.size) { PH.sel.clear(); $$(".thumb.sel", phGrid).forEach(n => n.classList.remove("sel")); phSelUI(); }
});
phAlbum.addEventListener("change", () => { UIS.photos = { ...(UIS.photos || {}), album: phAlbum.value }; persist(); loadPhotos(true); });
phKind.addEventListener("change", () => loadPhotos(true));
let phST = 0; phSearch.addEventListener("input", () => { clearTimeout(phST); phST = setTimeout(() => loadPhotos(true), 350); });

/* viewer: pictures as JPEG (Windows can't show HEIC in the window), videos as they are */
const viewer = $("#viewer"), vBody = $("#vBody"), vName = $("#vName"), vFull = $("#vFull"); let vItem = null, vFiles = null;
/* Build 75 (NX075-07): a library photo shows in three steps: the grid's thumbnail at once, then a screen-size
   picture from the iPhone (at most 2048 px), then the whole photo only on "Load original" (Save to PC always
   saves the original). Opening another item or closing aborts whatever is still loading, so nothing piles up. */
let vAbort = null, vCloseT = 0, viewerContext = null, viewerGeneration = 0;
function stopViewerLoads() { if (vAbort) { vAbort.abort(); vAbort = null; } }
function openViewer(it, fileItem) {
  if (!it && !fileItem) return; stopViewerLoads();
  viewerGeneration++;
  viewerContext = {binding:ST?.browse_id, epoch:FI.epoch, root:FI.root, scope:FI.scope, seq:it ? PH.seq : FI.seq};
  // Build 75 review (MED-08): a close still finishing must not hide this viewer or drop its picture.
  if (vCloseT) { clearTimeout(vCloseT); vCloseT = 0; }
  vItem = it || null; vFiles = fileItem || null;
  vName.textContent = (it || fileItem).name; vFull.hidden = true; vFull.disabled = false; vFull.textContent = "Load original";
  dropBlob();
  if (it && it.is_video) vBody.innerHTML = `<video controls autoplay src="${phone(`/_nx_usb/photos/download?id=${q(it.id)}&format=original`)}"></video>`;
  // Build 67: a photo comes whole from the engine, which goes on from where the link stopped.
  else if (it) { vBody.innerHTML = '<div class="empty">Loading…</div>'; showLibraryPhoto(it); }
  else if (fileItem.video) vBody.innerHTML = `<video controls autoplay src="${fileItem.url}"></video>`;
  else if (fileItem.document) showDocument(fileItem);
  else if (fileItem.unsupported) viewerNote("This file cannot be previewed here. Use Save to PC to keep a copy.");
  else { vBody.innerHTML = '<div class="empty">Loading…</div>'; showFilePicture(fileItem); }
  const m = $("video", vBody); if (m) m.addEventListener("error", () => { if (!m.isConnected) return; vBody.innerHTML = '<div class="empty">This item can\'t be shown here. Save it to the PC to open it.</div>'; }, { once: true });
  viewer.hidden = false; requestAnimationFrame(() => viewer.classList.add("on")); $("#vClose").focus();
}
/* pictures from iPhone Files: the engine fetches them the way Save to PC does (build 56) */
let vBlob = "";
function dropBlob() { if (vBlob) { URL.revokeObjectURL(vBlob); vBlob = ""; } }
function viewerNote(text) { const d = document.createElement("div"); d.className = "empty"; d.textContent = text; vBody.innerHTML = ""; vBody.appendChild(d); }
// The small thumbnail is drawn as large as the photo will be, softened, until a sharper picture arrives.
function fitUp(img) {
  const w = img.naturalWidth, h = img.naturalHeight, bw = vBody.clientWidth - 48, bh = vBody.clientHeight - 24;
  if (!w || !h || bw <= 0 || bh <= 0) return;
  const k = Math.min(bw / w, bh / h); img.style.width = Math.round(w * k) + "px"; img.style.height = Math.round(h * k) + "px";
}
// Shows a picture that arrived, once it is decoded, in place of what is there; false when the viewer moved on.
async function swapPicture(owner, blob, request) {
  const url = URL.createObjectURL(blob), img = new Image(); img.alt = ""; img.src = url;
  try { await img.decode(); } catch (e) { URL.revokeObjectURL(url); throw new Error("bad picture"); }
  if (request !== vAbort || (vItem !== owner && vFiles !== owner)) { URL.revokeObjectURL(url); return false; }
  dropBlob(); vBlob = url; vBody.innerHTML = ""; vBody.appendChild(img); return true;
}
async function viewerBlob(path, signal) { const r = await api(path, { raw: true, signal }); return r.blob(); }
async function showLibraryPhoto(it) {
  const ab = vAbort = new AbortController();
  // Tier 1: the grid's thumbnail, which the window usually has already.
  const low = new Image(); low.alt = ""; low.className = "vlow";
  low.onload = () => { if (vItem === it && low.isConnected) fitUp(low); };
  low.onerror = () => low.remove();
  low.src = phone(`/_nx_usb/photos/thumb?id=${q(it.id)}&size=320`);
  vBody.innerHTML = ""; vBody.appendChild(low);
  // Tier 2: a screen-size picture. An iPhone without it (501) or a failure falls back to the whole photo.
  try {
    const b = await viewerBlob(`/_nx_ui/iphone-photo-preview?id=${q(it.id)}&max=2048`, ab.signal);
    if (await swapPicture(it, b, ab)) vFull.hidden = false;
    return;
  } catch (err) {
    if (err.name === "AbortError" || vItem !== it || vAbort !== ab) return;
  }
  await showWholePhoto(it, ab);
}
// Tier 3: the whole photo (as JPEG for the window).
async function showWholePhoto(it, ab) {
  try {
    const b = await viewerBlob(`/_nx_ui/iphone-photo?id=${q(it.id)}&format=jpeg`, ab.signal);
    if (await swapPicture(it, b, ab)) vFull.hidden = true;
  } catch (err) {
    if (err.name === "AbortError" || vItem !== it || vAbort !== ab) return;
    if (err.message === "bad picture") viewerNote("This photo arrived but can't be shown here. Save it to the PC to open it.");
    else viewerNote(why(err) || "This photo couldn't be loaded.");
  }
}
vFull.onclick = async () => {
  const it = vItem; if (!it || !vAbort) return;
  vFull.disabled = true; vFull.textContent = "Loading…";
  const ab = vAbort;
  try {
    const b = await viewerBlob(`/_nx_ui/iphone-photo?id=${q(it.id)}&format=jpeg`, ab.signal);
    if (await swapPicture(it, b, ab)) vFull.hidden = true;
  } catch (err) {
    if (err.name === "AbortError" || vItem !== it || vAbort !== ab) return;
    vFull.disabled = false; vFull.textContent = "Load original";
    toast("warn", err.message === "bad picture" ? "The original can't be shown here. Save it to the PC to open it." : (why(err) || "The original couldn't be loaded."));
  }
};
async function showFilePicture(fileItem) {
  dropBlob();
  const ab = vAbort = new AbortController();
  const e = fileItem.entry, src = `/_nx_ui/iphone-picture?root=${q(FI.root)}&path=${q(e.path)}` + fileGuard(e);
  try {
    const b = await viewerBlob(src, ab.signal);
    await swapPicture(fileItem, b, ab);
  } catch (err) {
    if (err.name === "AbortError" || vFiles !== fileItem) return;
    viewerNote(err.message === "bad picture" ? "This picture can't be shown here. Save it to the PC to open it." : (why(err) || "This picture couldn't be loaded."));
  }
}
// Build 75 review (MED-08): closing forgets the item, so a picture still decoding is dropped, not kept.
function closeViewer() {
  ++viewerGeneration; viewerContext = null;
  stopViewerLoads(); vItem = null; vFiles = null; viewer.classList.remove("on");
  const v = $("video", vBody); if (v) v.pause();
  if (vCloseT) clearTimeout(vCloseT);
  vCloseT = setTimeout(() => { vCloseT = 0; viewer.hidden = true; vBody.innerHTML = ""; dropBlob(); }, 200);
}
async function showDocument(owner) {
  const abort = vAbort = new AbortController(), entry = owner.entry;
  viewerNote("Loading…");
  if (!entry.version || !entry.scope || !ST?.browse_id || entry.size > 8 * 1024 * 1024) {
    viewerNote("Preview unavailable. Refresh the folder or choose Save to PC."); return;
  }
  try {
    const path = `/_nx_ui/iphone-document?root=${q(FI.root)}&path=${q(entry.path)}` + fileGuard(entry);
    const blob = await viewerBlob(path, abort.signal);
    const text = await blob.text();
    if (abort !== vAbort || !viewerCurrent()) return;
    const pre = document.createElement("pre");
    pre.className = "phoneDocument"; pre.tabIndex = 0; pre.textContent = text;
    vBody.replaceChildren(pre);
  } catch (e) {
    if (abort === vAbort) viewerNote(e.status === 404 ? "This file is no longer on the iPhone." :
      e.status === 409 ? "Refresh the folder and try again." : "Preview unavailable. Refresh the folder or choose Save to PC.");
  }
}
async function stepPhoneViewer(delta) {
  if (!viewerCurrent()) { closeViewer(); return; }
  if (vFiles) {
    const visible = FI.view.filter(x => !x.dir && (VIEW_IMG.has(ext(x.name)) || VIEW_VID.has(ext(x.name)) || x === vFiles.entry));
    const next = visible[visible.indexOf(vFiles.entry) + delta];
    if (next) fiOpen(next);
    return;
  }
  const index = PH.items.indexOf(vItem) + delta;
  const generation = ++viewerGeneration;
  if (index >= PH.items.length && PH.more) await loadPhotos(false);
  if (generation === viewerGeneration && viewerCurrent() && PH.items[index]) openViewer(PH.items[index]);
}
$("#vClose").onclick = closeViewer;
// Build 63: a click on the empty space around the picture closes it too.
vBody.addEventListener("click", e => { if (e.target === vBody) closeViewer(); });
document.addEventListener("keydown", e => {
  if (viewer.hidden || !viewerContext || e.defaultPrevented) return;
  if (e.key === "Escape") { closeViewer(); return; }
  if (e.altKey || e.metaKey || e.ctrlKey || e.target.isContentEditable || e.target.closest?.("input,select,textarea,video,.phoneDocument")) return;
  if (e.key === "ArrowLeft" || e.key === "ArrowRight") {
    e.preventDefault(); stepPhoneViewer(e.key === "ArrowLeft" ? -1 : 1);
  }
});
function viewerCurrent() {
  const c = viewerContext;
  return c && phoneOk() && c.binding === ST?.browse_id && c.epoch === FI.epoch && (vItem ? c.seq === PH.seq && PH.items.includes(vItem) :
    vFiles && FI.ready && c.seq === FI.seq && c.root === FI.root && c.scope === FI.scope && FI.view.includes(vFiles.entry));
}
$("#vSave").onclick = () => { if (!viewerCurrent()) { closeViewer(); return; } if (vItem) savePhotos([vItem]); else if (vFiles) saveFiles([vFiles.entry]); };

/* save: to the shared folder, or one ZIP in a folder you choose */
const photoItem = it => ({ kind: "photo", id: it.id, name: it.name, format: "original" });
const selPhotos = () => [...PH.sel].sort((a, b) => a - b).map(i => PH.items[i]).filter(Boolean);
async function saveToPc(items, what) {
  if (!items.length) return;
  pollSoon();
  try {
    const r = await api("/_nx_ui/save-from-iphone", { method: "POST", json: { items } });
    toast("ok", `Saved ${r.saved === 1 ? "1 item" : `${r.saved} items`} to ${baseName(r.destination)}`);
  } catch (e) {
    if (e.status === 409 && e.message === "Save to PC cancelled.") toast("warn", e.message);
    else if (e.status === 409) toast("warn", e.message || "Save to PC is busy.");
    else phoneFail(e, `Couldn't save ${what}`);
  } finally { pollSoon(); }
}
function savePhotos(list) { return saveToPc(list.map(photoItem), list.length === 1 ? "the photo" : "the photos"); }
phSave.onclick = () => savePhotos(selPhotos());
async function pickFolder(title) {
  if (TAURI && TAURI.dialog) { try { const d = await TAURI.dialog.open({ directory: true, title, defaultPath: ST && ST.shared_root || undefined }); return Array.isArray(d) ? d[0] : d; } catch (e) { return null; } }
  return ST && ST.shared_root;
}
function zipName(kind) { const d = new Date(); const p = n => String(n).padStart(2, "0"); return `iPhone ${kind} ${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())} ${p(d.getHours())}.${p(d.getMinutes())}.zip`; }
async function zipToPc(items, kind) {
  if (!items.length) return;
  const epoch = FI.epoch, binding = ST?.browse_id, seq = kind === "files" ? FI.seq : PH.seq;
  const dir = await pickFolder("Save the ZIP in"); if (!dir) return;
  if (!phoneOk() || FI.epoch !== epoch || binding !== ST?.browse_id || seq !== (kind === "files" ? FI.seq : PH.seq)) {
    toast("warn", "The iPhone selection changed. Refresh and select the items again."); return;
  }
  await startJob("/_nx_ui/zip-from-iphone", { items, dest: child(dir, zipName(kind)) }, "Couldn't make the ZIP");
}
phZip.onclick = () => zipToPc(selPhotos().map(photoItem), "photos");

async function startPhotos(retried = false) {
  if (!phoneLinked() || needsReadiness) return;
  if (!PH.albums.length && !(await loadAlbums(retried))) return;
  if (!PH.items.length && !PH.loading) return loadPhotos(true, retried);
}
onShow.photos = () => startPhotos();


/* ================= IPHONE FILES ================= */
const fiRoot = $("#fiRoot"), fiSearch = $("#fiSearch"), fiSel = $("#fiSel"), fiNew = $("#fiNew"), fiUp = $("#fiUp"), fiZip = $("#fiZip"), fiSave = $("#fiSave");
const fiBack = $("#fiBack"), fiCrumbs = $("#fiCrumbs"), fiList = $("#fiList"), filePick = $("#filePick"), fiMore = $("#fiMore");
const FI = { level: "all", ready: false, scope: "", lastFolder: null, resumeFolder: null, epoch: 0, roots: [], root: "", path: "/", hist: [], items: [], view: [], seq: 0 };
// Build 87: what this PC may do on the iPhone, as the iPhone says it with its places and with each list. An older app says nothing and allows all.
const FI_LEVELS = ["nothing", "look", "add", "all"];
const fiLevel = r => { if (r && !r.error) FI.level = r.level === undefined ? "all" : FI_LEVELS.includes(r.level) ? r.level : "look"; };
const fiMay = need => FI_LEVELS.indexOf(FI.level) >= FI_LEVELS.indexOf(need);
// The same words as the iPhone's own, which comes when this page is behind.
const fiNo = need => fiMay(need) ? "" : FI.level === "add" ? "On this iPhone, this PC may look, copy and add. What is there already stays as it is." : "On this iPhone, this PC may only look and copy.";
const fiJoin = (dir, name) => (dir === "/" ? "/" : dir.replace(/\/+$/, "") + "/") + name;
const fiParent = p => { const s = p.replace(/\/+$/, ""); const i = s.lastIndexOf("/"); return i <= 0 ? "/" : s.slice(0, i); };
// Build 80 (NX080-04): the order of the iPhone's files, kept apart from UIS.files (which another iPhone clears).
// An unknown saved key falls back to Name.
const fiSort = () => { const s = UIS.filesSort; return s && typeof s.key === "string" && Object.hasOwn(SORT_LABELS, s.key) ? { key: s.key, desc: !!s.desc } : { key: "name", desc: false }; };
const fiEntry = e => ({ scope: e.scope || FI.scope, version: e.version || "", name: e.name, path: e.path, dir: !!e.is_dir, size: e.size, mtime: e.mtime, note: e.note, phone: true });
const VIEW_IMG = new Set(["jpg", "jpeg", "png", "gif", "webp", "bmp"]), VIEW_VID = new Set(["mp4", "m4v", "mov", "webm"]);
function fiInvalidate(retried = false) {
  if (!retried) clearListingRetry("files");
  if (vFiles) closeViewer();
  FI.ready = false; FI.scope = ""; FI.items = []; FI.view = []; FI.seq++;
  fiList.innerHTML = ""; fiSelUI();
}
function fiTarget() {
  if (!fiMay("add")) { toast("warn", fiNo("add")); return null; }
  if (!phoneOk() || !FI.ready || !FI.root || !FI.scope) {
    toast("warn", "Open a writable folder on an updated iPhone first."); return null;
  }
  return { root: FI.root, folder: FI.path, scope: FI.scope, epoch: FI.epoch, items: FI.items.slice() };
}
async function loadRoots(retried = false) {
  fiInvalidate(retried);
  const epoch = FI.epoch, seq = FI.seq;
  try {
    const r = await listingRead("/_nx_usb/roots");
    if (epoch !== FI.epoch || seq !== FI.seq) return false;
    if (!Array.isArray(r.roots)) throw new ApiError(0, "Incomplete folder list.");
    fiLevel(r);
    FI.roots = r.roots.filter(x => !x.is_photos);
    if (FI.resumeFolder && !FI.roots.some(r => r.id === FI.resumeFolder.root)) FI.resumeFolder = null;
    const keep = FI.root || FI.resumeFolder?.root || UIS.files?.root || "";
    fiRoot.innerHTML = FI.roots.map(x => `<option value="${esc(x.id)}">${esc(x.title)}</option>`).join("");
    // Build 79 (NX079-05): nothing chosen yet: the place the iPhone names for it (On My iPhone, once a folder
    // was added there), else its first one, NewExplorer's own files.
    const start = FI.roots.find(x => x.start === true) || FI.roots[0];
    FI.root = FI.roots.some(x => x.id === keep) ? keep : (start ? start.id : "");
    fiRoot.value = FI.root;
    if (!FI.roots.length) { fiList.innerHTML = '<div class="empty">No folders are shared from the iPhone. Turn on file sharing in NewExplorer on your iPhone.</div>'; }
    if (retried && !FI.roots.length) clearListingRetry("files", true);
    return FI.roots.length > 0;
  } catch (e) {
    if (epoch === FI.epoch && seq === FI.seq &&
        !listingFailed("files", e, () => seq === FI.seq, () => startFiles(true))) phoneFail(e, "Couldn't load the iPhone folders");
    return false;
  }
}
function fiCrumbsHTML() {
  const rt = FI.roots.find(x => x.id === FI.root); const parts = FI.path.split("/").filter(Boolean);
  const c = [{ label: rt ? rt.title : "iPhone", path: "/" }]; let acc = "";
  parts.forEach(s => { acc += "/" + s; c.push({ label: s, path: acc }); });
  fiCrumbs.innerHTML = c.map((n, i) => `<span style="color: #AEAEB2">›</span><span class="crumb" data-p="${esc(n.path)}" style="padding: 4px 10px; border-radius: 999px; ${i === c.length - 1 ? "background: rgba(0,0,0,.06); color: #1D1D1F" : "color: #6E6E73"}">${esc(n.label)}</span>`).join("");
  const end = () => { fiCrumbs.scrollLeft = fiCrumbs.scrollWidth; }; end(); requestAnimationFrame(end);
}
function fiRender(items, emptyText) {
  fiAnchor = undefined;
  FI.view = items;
  fiList.innerHTML = items.length ? items.map((it, i) => rowHTML(it, i)).join("") : `<div class="empty">${esc(emptyText || "This folder is empty.")}</div>`;
  $$(".row", fiList).forEach(r => r.draggable = false);
  fiSelUI();
}
async function fiLoad(path, dir = 1, push = false, retryScope = null) {
  if (!phoneLinked() || !FI.root || (retryScope === null && !phoneOk())) return;
  const root = FI.root, search = fiSearch.value;
  const scope = retryScope ?? (path === FI.path ? FI.scope : "");
  fiInvalidate(retryScope !== null);
  const my = FI.seq, old = FI.path;
  const fade = anim(fiList, [{ opacity: 1, transform: "none" }, { opacity: 0, transform: `translateX(${-14 * dir}px)` }], 120, { fill: "forwards" }).finished;
  try {
    const [r] = await Promise.all([listingRead(`/_nx_usb/files/list?root=${q(FI.root)}&path=${q(path)}`), fade]);
    if (my !== FI.seq) return;
    if (!Array.isArray(r.entries)) throw new ApiError(0, "Incomplete folder list.");
    fiLevel(r);
    if (retryScope && r.scope !== retryScope) throw new ApiError(409, "The folder changed. Open it again.");
    if (push && old !== path) FI.hist.push(old);
    FI.path = path; FI.scope = r.scope || ""; FI.ready = true; FI.items = sortItems((r.entries || []).map(fiEntry), fiSort()); fiSearch.value = "";
    fiRender(FI.items); fiCrumbsHTML();
    FI.resumeFolder = null;
    FI.lastFolder = { root, path, scope: FI.scope };
    UIS.files = { root: FI.root, path: FI.path }; persist();
    if (retryScope !== null) clearListingRetry("files", true);
  } catch (e) {
    if (my !== FI.seq) return;
    if (FI.resumeFolder && (e.status === 404 || e.status === 409)) {
      FI.resumeFolder = FI.lastFolder = null;
      return fiLoad("/", 1, false, "");
    }
    if (path !== "/" && e.status === 404 && dir === 1 && !push && !retryScope) return fiLoad("/", 1, false, retryScope);
    const current = () => my === FI.seq && FI.root === root && FI.path === old && !FI.scope && fiSearch.value === search;
    // This place was closed for this PC on the iPhone: the other ones are still there.
    if (e.status === 403 && retryScope === null) {
      phoneFail(e, "Couldn't open that folder");
      const ok = await loadRoots();
      if (ok && FI.root !== root) return fiLoad("/", 1, false, "");
    } else if (!listingFailed("files", e, current, () => fiLoad(path, dir, push, scope)))
      phoneFail(e, "Couldn't open that folder");
  }
  if (my !== FI.seq) return;
  fiList.getAnimations && fiList.getAnimations().forEach(a => a.cancel());
  anim(fiList, [{ opacity: 0, transform: `translateX(${14 * dir}px)` }, { opacity: 1, transform: "none" }], 240);
}
const fiRefresh = () => fiLoad(FI.path, 0, false);
fiRoot.addEventListener("change", async () => {
  FI.resumeFolder = FI.lastFolder = null;
  FI.root = fiRoot.value; FI.scope = ""; FI.hist = [];
  if (listingRetry?.page !== "files") return fiLoad("/", 1, false);
  // The new root's authenticated read replaces the abandoned retry. A late
  // completion for the previous root cannot clear it or unlock the panel.
  const pending = listingRetry = { ...listingRetry, attempt: 0, busy: true };
  pending.button.disabled = true;
  try { await fiLoad("/", 1, false, ""); }
  finally { if (listingRetry === pending) clearListingRetry(); }
});
fiBack.onclick = () => { const h = FI.hist.pop(); if (h !== undefined) fiLoad(h, -1, false); else if (FI.path !== "/") fiLoad(fiParent(FI.path), -1, false); else bump(fiBack); };
fiCrumbs.addEventListener("click", e => { const c = e.target.closest(".crumb"); if (c && c.dataset.p !== FI.path) fiLoad(c.dataset.p, -1, true); });
let fiST = 0;
fiSearch.addEventListener("input", () => { clearTimeout(fiST); fiST = setTimeout(fiDoSearch, 300); });
fiSearch.addEventListener("keydown", e => { if (e.key === "Escape") { fiSearch.value = ""; fiRender(FI.items); } });
async function fiDoSearch() {
  if (!FI.ready) return;
  const t = fiSearch.value.trim(); if (!t) { fiRender(FI.items); return; }
  if (t.length < 2) { const l = t.toLowerCase(); fiRender(FI.items.filter(i => i.name.toLowerCase().includes(l)), `Nothing here matches “${t}”.`); return; }
  const my = ++FI.seq;
  try { const r = await api(phone(`/_nx_usb/files/search?root=${q(FI.root)}&path=${q(FI.path)}&q=${q(t)}`)); if (my !== FI.seq || fiSearch.value.trim() !== t) return; fiRender(sortItems((r.results || []).map(fiEntry), fiSort()), `Nothing matches “${t}”.`); }
  catch (e) { phoneFail(e, "Couldn't search"); }
}
const fiSelItems = () => $$(".row.sel", fiList).map(n => FI.view[+n.dataset.i]).filter(Boolean);
// Build 80 (NX080-04): sorts what is shown at once, without asking the iPhone again, and keeps the selection.
function fiSetSort(key) {
  const s = nextSort(fiSort(), key); UIS.filesSort = s; persist();
  if (!FI.ready) return;
  const sel = new Set(fiSelItems().map(i => i.path)), searching = FI.view !== FI.items;
  sortItems(FI.items, s);
  if (!FI.view.length) return;
  fiRender(searching ? sortItems(FI.view.slice(), s) : FI.items, fiList.querySelector(".empty")?.textContent);
  $$(".row", fiList).forEach(n => { n.style.animation = "none"; if (sel.has(FI.view[+n.dataset.i]?.path)) n.classList.add("sel"); });
  fiSelUI();
}
function fiSelUI() {
  const s = fiSelItems(), ok = phoneOk();
  fiSel.textContent = s.length ? (s.length === 1 ? "1 selected" : `${s.length} selected`) : "";
  const files = s.length && s.every(x => !x.dir);
  fiSave.disabled = fiZip.disabled = !files || !ok;
  fiNew.disabled = fiUp.disabled = !ok || !FI.ready || !FI.scope || !fiMay("add");
  fiNew.title = fiUp.title = fiNo("add");
}
let fiAnchor;
fiList.addEventListener("click", e => {
  if (boxJustEnded()) return;
  const r = e.target.closest(".row"); if (!r || e.target.closest("input")) { if (!r) { $$(".row.sel", fiList).forEach(n => n.classList.remove("sel")); fiSelUI(); } return; }
  if (e.shiftKey && fiAnchor !== undefined) { selectRange(fiList, ".row", fiAnchor, +r.dataset.i, e.ctrlKey || e.metaKey); sfx("sel"); fiSelUI(); return; }
  fiAnchor = +r.dataset.i;
  if (A.click1 && !(e.ctrlKey || e.metaKey)) { fiOpen(FI.view[+r.dataset.i]); return; }
  if (!(e.ctrlKey || e.metaKey)) $$(".row.sel", fiList).forEach(n => n !== r && n.classList.remove("sel"));
  r.classList.toggle("sel", (e.ctrlKey || e.metaKey) ? !r.classList.contains("sel") : true);
  sfx("sel"); fiSelUI();
});
fiList.addEventListener("dblclick", e => { if (A.click1) return; const r = e.target.closest(".row"); if (r && !e.target.closest("input")) fiOpen(FI.view[+r.dataset.i]); });
function fileGuard(it) {
  return (it.version ? "&version=" + q(it.version) : "") + (it.scope ? "&scope=" + q(it.scope) : "");
}
function fiOpen(it) {
  if (!it) return;
  if (it.dir) { fiLoad(it.path, 1, true); return; }
  const x = ext(it.name), url = phone(`/_nx_usb/files/download?root=${q(FI.root)}&path=${q(it.path)}` + fileGuard(it));
  if (VIEW_IMG.has(x) || VIEW_VID.has(x)) openViewer(null, { name: it.name, url, video: VIEW_VID.has(x), entry: it });
  else {
    const document = ["txt","md","log","json","csv"].includes(x);
    openViewer(null, { name: it.name, entry: it, document, unsupported: !document });
  }
}
const fileItem = it => ({ kind: "file", root: FI.root, path: it.path, name: it.name, version: it.version, scope: it.scope || FI.scope });
function saveFiles(list) { return saveToPc(list.filter(i => !i.dir).map(fileItem), list.length === 1 ? `“${list[0].name}”` : "the files"); }
fiSave.onclick = () => saveFiles(fiSelItems());
fiZip.onclick = () => zipToPc(fiSelItems().filter(i => !i.dir).map(fileItem), "files");
fiNew.onclick = async () => {
  const dest = fiTarget(); if (!dest) return;
  let name = "New folder", n = 2; const names = new Set(FI.items.map(i => i.name.toLowerCase()));
  while (names.has(name.toLowerCase())) name = `New folder ${n++}`;
  try {
    await api(phone(`/_nx_usb/files/mkdir?root=${q(dest.root)}&scope=${q(dest.scope)}&path=${q(fiJoin(FI.path, name))}`), { method: "POST" });
    sfx("fFolder"); await fiRefresh();
    const i = FI.view.findIndex(x => x.name === name), row = $(`.row[data-i="${i}"]`, fiList);
    if (row) { row.classList.add("add", "sel"); row.scrollIntoView({ block: "nearest" }); setTimeout(() => fiRename(row), 200); }
  } catch (e) { phoneFail(e, "Couldn't create the folder"); }
};
function fiRename(row) {
  const root = FI.root, it = FI.view[+row.dataset.i]; if (!FI.ready || !it || !it.version || !row.isConnected) return;
  if (!fiMay("all")) { toast("warn", fiNo("all")); return; }
  const nm = row.children[1].firstElementChild, old = it.name, inp = document.createElement("input"); inp.className = "ren"; inp.value = old; inp.setAttribute("aria-label", "New name");
  nm.textContent = ""; nm.appendChild(inp); inp.focus(); const dot = it.dir ? -1 : old.lastIndexOf("."); inp.setSelectionRange(0, dot > 0 ? dot : old.length);
  let done = false;
  const fin = async ok => {
    if (done) return; done = true; const v = inp.value.trim(); nm.textContent = ok && v ? v : old;
    if (!(ok && v && v !== old)) return;
    if (/[\\/]/.test(v)) { nm.textContent = old; toast("warn", "A name can't contain / or \\."); return; }
    try { await api(phone(`/_nx_usb/files/rename?root=${q(root)}&version=${q(it.version)}&from=${q(it.path)}&to=${q(fiJoin(fiParent(it.path), v))}`), { method: "POST" }); sfx("fRename"); fiRefresh(); }
    catch (e) { nm.textContent = old; phoneFail(e, "Couldn't rename"); }
  };
  inp.addEventListener("keydown", e => { e.stopPropagation(); if (e.key === "Enter") fin(true); if (e.key === "Escape") fin(false); });
  inp.addEventListener("blur", () => fin(true));
}
async function fiDelete(items) {
  if (!items.length || !FI.ready || !phoneOk()) return;
  if (!fiMay("all")) { toast("warn", fiNo("all")); return; }
  if (items.some(it => !it.version || !FI.view.includes(it))) { toast("warn", "Refresh the folder on an updated iPhone first."); return; }
  const root = FI.root, epoch = FI.epoch, seq = FI.seq;
  const batch = items.map(({path, version}) => ({path, version}));
  const n = items.length === 1 ? '“' + items[0].name + '”' : items.length + " items";
  if (!(await confirmDlg("Delete " + n + " from the iPhone?", "It's removed from the iPhone.", "Delete"))) return;
  let ok = 0;
  for (const it of batch) {
    if (epoch !== FI.epoch || !phoneOk()) { toast("warn", "The phone connection changed. Deletion stopped."); break; }
    try {
      await api(phone("/_nx_usb/files/item?root=" + q(root) + "&path=" + q(it.path) + "&version=" + q(it.version)), {method: "DELETE"});
      ok++;
    } catch (e) { phoneFail(e, "Couldn't delete the selected item"); break; }
  }
  if (ok) sfx("fDelete");
  if (seq === FI.seq && FI.ready) await fiRefresh();
}
function fiMenu(s, cx, cy) {
  const one = s.length === 1 ? s[0] : null; closeMenu();
  const m = document.createElement("div"); m.className = "menu"; m.setAttribute("role", "menu");
  let h = "";
  if (s.length) {
    if (one) h += MB("open", one.dir ? "Open" : "Open");
    if (s.every(x => !x.dir)) h += MB("save", "Save to PC") + MB("zip", "Save as ZIP");
    if (one) h += MB("rename", "Rename", "", fiNo("all"));
    h += "<hr>" + MB("delete", "Delete", "danger", fiNo("all"));
  } else h += MB("newf", "New folder", "", fiNo("add")) + MB("add", "Add files", "", fiNo("add")) + MB("refresh", "Refresh") + sortMenuHTML(fiSort());
  m.innerHTML = h; const wr = ws.getBoundingClientRect(); placeMenu(m, cx - wr.left, cy - wr.top);
  m.addEventListener("click", ev => {
    const a = ev.target.closest("button")?.dataset.a; if (!a) return; closeMenu();
    if (a === "open") fiOpen(one); if (a === "save") saveFiles(s); if (a === "zip") fiZip.onclick();
    if (a === "rename") fiRename($(".row.sel", fiList)); if (a === "delete") fiDelete(s);
    if (a === "newf") fiNew.onclick(); if (a === "add") fiUp.onclick(); if (a === "refresh") fiRefresh();
    if (a.startsWith("sort-")) fiSetSort(a.slice(5));
  });
}
fiList.addEventListener("contextmenu", e => {
  e.preventDefault(); const r = e.target.closest(".row");
  if (r && !r.classList.contains("sel")) { $$(".row.sel", fiList).forEach(n => n.classList.remove("sel")); r.classList.add("sel"); fiSelUI(); }
  // Build 80 (R1-11): an empty place opens the folder's menu, as in This PC; the selection stays.
  fiMenu(r ? fiSelItems() : [], e.clientX, e.clientY);
});
// Build 80 (NX080-04): ⋯ at the end of the path row opens the menu of the empty list, as in This PC's panes.
fiMore.onclick = e => { e.stopPropagation(); if (!phoneOk()) return; const r = fiMore.getBoundingClientRect(); fiMenu([], r.left, r.bottom + 4); };
document.addEventListener("keydown", e => {
  if (!e.target.closest) return;
  if (cur !== "files" || e.target.closest("input,select,textarea") || !scrim.hidden || !viewer.hidden || menuEl) return;
  if (!phoneOk()) {
    if (e.key === "F5" || e.key === "Backspace") e.preventDefault();
    return;
  }
  const s = fiSelItems();
  if (e.key === "Delete" && s.length) { e.preventDefault(); fiDelete(s); }
  else if (e.key === "F2" && s.length === 1) { e.preventDefault(); fiRename($(".row.sel", fiList)); }
  else if (e.key === "Enter" && s.length === 1) { e.preventDefault(); fiOpen(s[0]); }
  else if (e.key === "Backspace") { e.preventDefault(); fiBack.onclick(); }
  else if (e.key === "F5") { e.preventDefault(); fiRefresh(); }
  else if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === "a") { e.preventDefault(); $$(".row", fiList).forEach(n => n.classList.add("sel")); sfx("sel"); fiSelUI(); }
  else if (e.key === "ArrowDown" || e.key === "ArrowUp") {
    e.preventDefault(); const all = $$(".row", fiList); if (!all.length) return; const sel = $$(".row.sel", fiList);
    const i = sel.length ? all.indexOf(sel[sel.length - 1]) : -1; const n = all[Math.max(0, Math.min(all.length - 1, i + (e.key === "ArrowDown" ? 1 : -1)))];
    all.forEach(x => x.classList.toggle("sel", x === n)); n.scrollIntoView({ block: "nearest" }); sfx("sel"); fiSelUI();
  }
});

/* sending to the iPhone: picked files go through the engine (progress, pause, cancel on Home); dropped files upload directly */
// Build 79 (NX079-05): Send to iPhone from This PC goes to the folder open in iPhone Files. With none open that can
// take files (nothing chosen yet, or the list of places) it goes to NewExplorer's own files, as it always did.
async function sendTarget() {
  if (FI.ready && FI.root && FI.scope) return fiTarget();
  const epoch = FI.epoch;
  try {
    const r = await listingRead("/_nx_usb/files/list?root=app_files&path=%2F");
    if (epoch !== FI.epoch) return null;
    fiLevel(r);
    if (r.scope) return { root: "app_files", folder: "/", scope: r.scope, epoch, items: (r.entries || []).map(fiEntry) };
  } catch (e) {
    // App files may not be shared: then a folder has to be open.
    if (epoch !== FI.epoch) return null;
    if (e.status === 401 || e.status === 0) { phoneFail(e, "Couldn't send to the iPhone"); return null; }
  }
  return fiTarget();
}
async function sendToIphone(paths, dest) {
  if (!paths.length || !phoneOk()) return;
  dest = dest || await sendTarget();
  if (!dest || dest.epoch !== FI.epoch) return;
  const {root,folder,scope} = dest;
  const id = await startJob("/_nx_ui/send-to-iphone", {root, folder, scope, files: paths}, "Couldn't send to the iPhone");
  if (id) onJobEnd(id).then(() => { if (cur === "files") fiRefresh(); });
}
fiUp.onclick = async () => {
  const dest = fiTarget(); if (!dest) return;
  if (TAURI && TAURI.dialog) {
    let r; try { r = await TAURI.dialog.open({ multiple: true, title: "Add files to the iPhone" }); } catch (e) { return; }
    const paths = Array.isArray(r) ? r : r ? [r] : []; if (paths.length) sendToIphone(paths, dest);
  } else { filePick.destination = dest; filePick.click(); }
};
filePick.addEventListener("change", () => { const f = [...filePick.files]; filePick.value = ""; uploadFiles(f, filePick.destination); });
const fiCard = fiList.closest(".pcard");
fiCard.addEventListener("dragover", e => { if (!phoneOk() || !fiMay("add") || !e.dataTransfer || ![...e.dataTransfer.types].includes("Files")) return; e.preventDefault(); e.dataTransfer.dropEffect = "copy"; fiCard.classList.add("drop"); });
fiCard.addEventListener("dragleave", e => { if (!fiCard.contains(e.relatedTarget)) fiCard.classList.remove("drop"); });
fiCard.addEventListener("drop", e => { fiCard.classList.remove("drop"); if (!phoneOk()) return; e.preventDefault(); uploadFiles([...e.dataTransfer.files]); });
async function uploadFiles(files, dest = fiTarget()) {
  files = files.filter(f => f && f.size >= 0);
  if (!files.length || !dest) return;
  const reserved = new Map(dest.items.map(it => [it.name.toLowerCase(), it]));
  const job = crypto.randomUUID().replaceAll("-", "");
  let ok = 0;
  for (const f of files) {
    let name = f.name, version = "";
    const conflict = reserved.get(name.toLowerCase());
    if (conflict) {
      // Who may only add isn't asked, because there is one answer.
      if (!conflict.dir && conflict.version && fiMay("all") && await confirmDlg("Replace “" + name + "” on the iPhone?", "Replace only this file.", "Replace", "Keep both")) {
        version = conflict.version;
      } else {
        const d = name.lastIndexOf("."), b = d > 0 ? name.slice(0,d) : name, ext = name.slice(b.length);
        let n = 2;
        do { name = b + " (" + (n++) + ")" + ext; } while (reserved.has(name.toLowerCase()));
      }
    }
    if (!phoneOk() || dest.epoch !== FI.epoch) { toast("warn", "The phone connection changed. Upload stopped."); break; }
    const query = new URLSearchParams({root:dest.root, path:fiJoin(dest.folder, name), scope:dest.scope, version,
      overwrite: version ? "1" : "0", job, index:String(ok + 1), count:String(files.length)});
    try {
      await api(phone("/_nx_usb/files/upload?" + query.toString().replaceAll("+","%20")), {method:"PUT", body:f, type:"application/octet-stream"});
      reserved.set(name.toLowerCase(), {}); ok++;
    } catch (e) { phoneFail(e, "Couldn't send “" + f.name + "”"); break; }
  }
  if (ok) { sfx(ok === files.length ? "tDone" : "tFail"); toast(ok === files.length ? "ok" : "warn", "Sent " + ok + " of " + files.length + " files"); }
  if (dest.scope === FI.scope && FI.ready) await fiRefresh();
}

async function startFiles(retried = false) {
  if (!phoneLinked() || needsReadiness) return;
  if (!FI.roots.length && !(await loadRoots(retried))) return;
  const saved = FI.resumeFolder;
  if (saved && saved.root === FI.root) return fiLoad(saved.path, 1, false, saved.scope);
  if (!FI.items.length) { const s = UIS.files || {}; return fiLoad(s.root === FI.root && s.path ? s.path : "/", 1, false, retried ? "" : null); }
}
onShow.files = () => startFiles();
// Build 87: iPhone Files with this folder open.
function phoneShow(root, folder) {
  if (!phoneOk()) return;
  if (!FI.roots.some(x => x.id === root)) { UIS.files = { root, path: folder }; go("files"); return; }
  const same = FI.root === root && FI.path === folder && FI.ready;
  if (!same) { if (FI.root !== root) { FI.root = fiRoot.value = root; FI.hist = []; } FI.scope = ""; FI.resumeFolder = null; }
  go("files"); if (!same) fiLoad(folder, 1, false);
}


/* ================= SETTINGS ================= */
const sp = pages.settings;
function rangeFill(r) { r.style.setProperty("--p", ((r.value - r.min) / (r.max - r.min) * 100) + "%"); }
function renderSounds() {
  const box = $("#sgroups", sp), open = new Set($$(".sgrp.open", box).map(g => g.dataset.g));
  box.innerHTML = GROUPS.map(([g, title]) => {
    const ids = Object.keys(EV).filter(id => EV[id].g === g);
    const rows = ids.map(id => {
      const e = EV[id], c = S.ev[id];
      return `<div class="srow" data-id="${id}"><div class="nm">${esc(e.name)}</div>
<select class="sel2" aria-label="Sound for ${esc(e.name)}">${e.voices.map((v, i) => `<option value="${i}"${i === c.voice ? " selected" : ""}>${VOICES[v][0]}</option>`).join("")}</select>
<input type="range" min="0" max="100" value="${Math.round(c.v * 100)}" aria-label="Volume for ${esc(e.name)}">
<button class="play" aria-label="Preview ${esc(e.name)}">${SVG.speaker}</button>
<label class="sw"><input type="checkbox"${c.on ? " checked" : ""} aria-label="${esc(e.name)}"><span></span></label></div>`;
    }).join("");
    return `<section class="card sgrp${open.has(g) ? " open" : ""}" data-g="${g}"><button class="hd" aria-expanded="${open.has(g)}">${SVG.chev}<b>${title}</b><small></small></button><div class="sbody"><div>${rows}</div></div></section>`;
  }).join("");
  $$("input[type=range]", box).forEach(rangeFill); groupCounts(); masterUI();
}
function groupCounts() { $$(".sgrp", sp).forEach(g => { const ids = Object.keys(EV).filter(id => EV[id].g === g.dataset.g); g.querySelector(".hd small").textContent = `${ids.filter(id => S.ev[id].on).length} of ${ids.length} on`; }); }
// The master switch keeps every per-event choice; it only mutes them.
function masterUI() { $("#mMaster", sp).checked = S.master; const v = $("#mVol", sp); v.value = Math.round(S.vol * 100); rangeFill(v); $("#sgroups", sp).classList.toggle("muted", !S.master); }
const sg = $("#sgroups", sp);
sg.addEventListener("click", e => {
  const hd = e.target.closest(".hd"); if (hd) { const g = hd.parentElement; g.classList.toggle("open"); hd.setAttribute("aria-expanded", g.classList.contains("open")); return; }
  const pl = e.target.closest(".play"); if (pl) { const id = pl.closest(".srow").dataset.id; playNow(id, true); pl.classList.remove("on"); pl.offsetWidth; pl.classList.add("on"); }
});
sg.addEventListener("change", e => {
  e.stopPropagation();
  const row = e.target.closest(".srow"); if (!row) return; const id = row.dataset.id, c = S.ev[id];
  if (e.target.matches(".sw input")) { c.on = e.target.checked; groupCounts(); if (c.on) playNow(id, true); }
  else if (e.target.matches("select")) { c.voice = +e.target.value; playNow(id, true); }
  else if (e.target.matches("input[type=range]")) { playNow(id, true); }
  saved();
});
sg.addEventListener("input", e => { if (e.target.matches("input[type=range]")) { rangeFill(e.target); S.ev[e.target.closest(".srow").dataset.id].v = e.target.value / 100; } });
$("#mMaster", sp).addEventListener("change", e => { S.master = e.target.checked; masterUI(); saved(); });
$("#mVol", sp).addEventListener("input", e => { S.vol = e.target.value / 100; rangeFill(e.target); });
$("#mVol", sp).addEventListener("change", () => { playNow("confirm", true); saved(); });
$("#sndReset", sp).addEventListener("click", async () => {
  if (!(await confirmDlg("Restore the default sounds?", "Every sound goes back to its first choice, volume and on or off setting.", "Restore"))) return;
  S = defSound(); renderSounds(); saved(); toast("ok", "Sound settings restored to the defaults");
});

/* appearance */
function appearUI() {
  $("#aTransp", sp).checked = A.transp; $("#aClick", sp).checked = !!A.click1; $("#aAnim", sp).checked = A.anim; $("#aReduce", sp).checked = A.reduce || sysReduce.matches;
  const g = $("#aGlass", sp), t = $("#aTint", sp); g.value = Math.round(A.glass * 100); t.value = Math.round(A.tint * 100); rangeFill(g); rangeFill(t);
  const live = A.transp && NATIVE.acrylic;
  $("#rGlass", sp).classList.toggle("dis", !live); $("#rTint", sp).classList.toggle("dis", !live); $("#rReduce", sp).classList.toggle("dis", !A.anim);
  const note = $("#acrNote", sp);
  if (!note.dataset.t) note.dataset.t = note.textContent;
  note.textContent = !TAURI ? note.dataset.t : NATIVE.acrylic ? note.dataset.t : "Windows isn't drawing see-through windows right now, so the app uses a solid light look. Turn on Transparency effects in Windows Settings, Personalization, Colors to bring the glass back. Windows 10 always uses the solid look.";
}
$("#aTransp", sp).addEventListener("change", e => { A.transp = e.target.checked; applyA(); appearUI(); saved(); });
$("#aClick", sp).addEventListener("change", e => { A.click1 = e.target.checked; saved(); });
function setLayout(on) { if (!!A.compact === on) return; A.compact = on; applyLayout(); saved(); sfx("sel"); }
$("#aLay", sp).addEventListener("change", e => setLayout(e.target.id === "aLayC"));
$("#lay").addEventListener("click", e => { const b = e.target.closest("[data-lay]"); if (b) setLayout(b.dataset.lay === "1"); });
$("#aAnim", sp).addEventListener("change", e => { A.anim = e.target.checked; applyA(); appearUI(); saved(); });
$("#aReduce", sp).addEventListener("change", e => { A.reduce = e.target.checked; applyA(); saved(); });
$("#aGlass", sp).addEventListener("input", e => { A.glass = e.target.value / 100; rangeFill(e.target); applyA(); });
$("#aTint", sp).addEventListener("input", e => { A.tint = e.target.value / 100; rangeFill(e.target); applyA(); });
["#aGlass", "#aTint"].forEach(s => $(s, sp).addEventListener("change", saved));
$("#apReset", sp).addEventListener("click", async () => {
  if (!(await confirmDlg("Restore the default appearance?", "Transparency, glass, tint, animations, the layout and double click to open go back to their first settings.", "Restore"))) return;
  A = { ...DEF_A }; applyA(); appearUI(); saved(); toast("ok", "Appearance restored to the defaults");
});
sysReduce.addEventListener && sysReduce.addEventListener("change", () => { applyA(); appearUI(); });

/* connection */
const cRoot = $("#cRoot", sp), cQrImg = $("#cQrImg", sp), cQrNote = $("#cQrNote", sp), cQrToken = $("#cQrToken", sp), cQrCert = $("#cQrCert", sp), cVer = $("#cVer", sp);
let qrUrl = "";
// Build 81: for whoever types the address, the pairing token and the certificate that the iPhone then asks about. They come and go with the QR code, which holds both too.
function codeShown(on) {
  cQrImg.hidden = !on;
  cQrToken.textContent = `Pairing token: ${ST.lan_token}`; cQrToken.hidden = !on || !ST.lan_token;
  cQrCert.textContent = `Certificate (SHA-256): ${ST.lan_fingerprint}`; cQrCert.hidden = !on || !ST.lan_fingerprint;
}
function connInfo() {
  if (!ST) return;
  cRoot.textContent = ST.shared_root || "Not set";
  cVer.textContent = `Companion ${ST.build_name || ST.version || NATIVE.build || ""}${ST.iphone_version ? ` · iPhone app ${ST.iphone_version}` : ""} · ${ST.hostname || ""}`.replace(/ · $/, "");
  if (!ST.lan_enabled) { codeShown(false); qrUrl = ""; cQrNote.textContent = "Turn on Share over Wi-Fi to pair over Wi-Fi."; return; }
  // Build 85: the engine looks up the address each time. Empty means that this PC is in no network now.
  if (!ST.lan_url) { codeShown(false); qrUrl = ""; cQrNote.textContent = "This PC isn't connected to a network. The code appears as soon as it is."; return; }
  cQrNote.textContent = ST.lan_url;
  const want = "/_nx_ui/pair-qr?v=" + q(ST.lan_url + (ST.lan_fingerprint || ""));
  if (want === qrUrl) return; qrUrl = want;
  const img = new Image();
  // An answer for an address that is over changes nothing.
  img.onload = () => { if (qrUrl !== want) return; cQrImg.src = img.src; codeShown(true); anim(cQrImg, [{ opacity: 0, transform: "scale(.96)" }, { opacity: 1, transform: "none" }], 260); };
  img.onerror = () => { if (qrUrl !== want) return; codeShown(false); cQrNote.textContent = "The pairing code isn't ready yet. Check that Share over Wi-Fi is on."; qrUrl = ""; };
  img.src = want;
}
$("#cRootBtn", sp).addEventListener("click", async () => {
  const dir = await pickFolder("Choose where iPhone photos and files are saved");
  if (!dir || dir === (ST && ST.shared_root)) return;
  try { await api("/_nx_ui/config", { method: "POST", json: { shared_root: dir } }); if (ST) ST.shared_root = dir; connInfo(); saved(); toast("ok", `Photos and files now save to ${baseName(dir)}`); }
  catch (e) { fail(e, "Couldn't change the folder"); }
});

/* ================= MY DEVICES ================= */
/* Build 85: every phone this PC trusts, in a list with its page beside it. It takes the place of "Trusted devices" in
   Settings (Build 76, NX076-09): a phone asks from its app and shows a code, you check the same code here and approve.
   Revoke ends the trust on both sides. Never shows a key. */
const dvMain = pages.devices, dvList = $("#dvList", dvMain), dvPage = $("#dvPage", dvMain), trustNote = $("#trustNote", dvMain);
const DV = { devs: [], sel: "", sig: "", asked: {}, busy: false, parts: [], told: new Set(), level: {} };

/* The drawings are ours: the shape comes from the table of models in the engine (phone_model.rs). */
const PHONE_SHAPE = {
  island: [9, '<rect x="16" y="6.5" width="12" height="3.6" rx="1.8" fill="#0b1524"/>'],
  notch: [8, '<path d="M14 4h16v1.5a3 3 0 0 1-3 3H17a3 3 0 0 1-3-3z" fill="#0b1524"/>'],
  home: [6, '<rect x="4" y="4" width="36" height="8" fill="#0b1524"/><rect x="4" y="60" width="36" height="8" fill="#0b1524"/><circle cx="22" cy="64" r="2.8" fill="none" stroke="#cfd8e6" stroke-width="1.2"/>'],
  plain: [6, ""]
};
let phoneSeq = 0;
function phoneSvg(shape, height, off) {
  const [r, extra] = PHONE_SHAPE[shape] || PHONE_SHAPE.plain, id = "ph" + ++phoneSeq;
  return `<svg viewBox="0 0 44 72" width="${Math.round(height * 44 / 72)}" height="${height}" aria-hidden="true"><defs><linearGradient id="${id}" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="${off ? "#c3cad5" : "#7cc0ff"}"/><stop offset="1" stop-color="${off ? "#98a2b1" : "#1257d6"}"/></linearGradient><clipPath id="c${id}"><rect x="4" y="4" width="36" height="64" rx="${r - 2}"/></clipPath></defs><rect x="1.5" y="1.5" width="41" height="69" rx="${r}" fill="${off ? "#7f8998" : "#0b1524"}"/><rect x="4" y="4" width="36" height="64" rx="${r - 2}" fill="url(#${id})"/><g clip-path="url(#c${id})">${extra}</g></svg>`;
}

/* Words. They take the kind of the phone from the phone itself, so none of them assumes an iPhone. */
function dvKind(d) { return d.system === "ios" ? "iPhone" : "phone"; }
function dvName(d) { return d.name || (d.system === "ios" ? "iPhone" : "Phone"); }
function dvHere(d) { return d.state === "approved" && !d.paused && !!d.connected; }
// Box sizes and free space as the phone itself counts them: 1000 to a step.
function dvGB(n) { const gb = (+n || 0) / 1e9; return gb >= 1000 ? (gb / 1000).toFixed(gb % 1000 < 50 ? 0 : 1) + " TB" : gb >= 10 ? Math.round(gb) + " GB" : gb.toFixed(1) + " GB"; }
function dvBox(d) { return d.box_gb ? dvGB(d.box_gb * 1e9) : dvGB(d.last.total); }
function dvWhen(sec, now = new Date()) {
  const t = new Date(sec * 1000), day = x => new Date(x.getFullYear(), x.getMonth(), x.getDate());
  const ago = Math.round((day(now) - day(t)) / 864e5), clock = t.toLocaleTimeString([], { hour: "numeric", minute: "2-digit" });
  if (ago === 0) return "today, " + clock; if (ago === 1) return "yesterday, " + clock;
  return t.toLocaleDateString([], t.getFullYear() === now.getFullYear() ? { day: "numeric", month: "long" } : { day: "numeric", month: "long", year: "numeric" });
}
/* Storage and battery of an earlier time: that time, until new ones have come. A phone that can be seen is asked every 30 seconds. */
function dvThen(d, asked) {
  const at = d.last && d.last.at; if (!at) return "";
  return !dvHere(d) || Date.now() / 1000 - at > 120 || asked === "older" || asked === "not_here" ? dvWhen(at) : "";
}
function dvWay(d) { return d.way === "usb" ? (d.wifi ? "Cable, Wi-Fi ready" : "Cable") : d.cable ? "Wi-Fi, cable ready" : "Wi-Fi"; }
const DV_PLACE = { photos: "Photos", app_files: "App files", on_my_iphone: "On My iPhone", icloud_drive: "iCloud Drive" };
function dvPlaces(d) {
  const l = d.last || {}, out = (l.shares || []).map(p => DV_PLACE[p]).filter(Boolean);
  if (l.folders) out.push(l.folders === 1 ? "1 folder" : `${l.folders} folders`);
  return out;
}
function dvAnd(list) { return list.length < 2 ? list.join("") : list.slice(0, -1).join(", ") + " and " + list[list.length - 1]; }
const DV_STATE = {
  pending: () => "Asks to be trusted",
  legacy: () => "Saved by an earlier version · pair again from the iPhone",
  revoked: d => d.revoked_by === "phone" ? `Revoked on the ${dvKind(d)}` : d.peer_confirmed ? "Revoked here" : "Revoked here · confirmation pending"
};
function dvLine(d) {
  if (d.state !== "approved") return (DV_STATE[d.state] || (() => d.state))(d);
  if (d.paused) return "Disconnected here";
  if (dvHere(d)) return dvWay(d);
  return d.seen ? "Last seen " + dvWhen(d.seen) : "Not seen yet";
}

/* The list. */
function dvRow(d, all, sel) {
  const here = dvHere(d), l = d.last || {}, more = [];
  if (here && l.free) more.push(dvGB(l.free) + " free"); if (here && l.battery != null) more.push(l.battery + " %");
  const then = more.length ? dvThen(d, DV.asked?.[d.pairing_id]?.said) : ""; if (then) more.push(more.pop() + " · " + then);
  // Build 76 review (B76-17): two phones with the same name each show their ID, which the phone shows too.
  const twin = d.short_id && all.filter(x => dvName(x).toLowerCase() === dvName(d).toLowerCase()).length > 1;
  return `<button type="button" class="dvrow${d.pairing_id === sel ? " on" : ""}" data-pid="${esc(d.pairing_id)}"${d.pairing_id === sel ? ' aria-current="true"' : ""}><span class="dvpic${here || d.state === "pending" ? "" : " off"}">${phoneSvg(d.shape, 32, !here && d.state !== "pending")}</span><span class="dvtx"><b>${esc(dvName(d))}${twin ? ` <span class="tid">· ID ${esc(d.short_id)}</span>` : ""}</b><small><i class="dvdot${here ? " here" : ""}"></i>${esc(dvLine(d))}</small>${more.length ? `<small>${esc(more.join(", "))}</small>` : ""}</span>${d.text ? '<span class="dvnew" title="A text waits here"></span>' : ""}</button>`;
}
function dvListHtml(devs, sel, ours) {
  const groups = [["Asks for trust", d => d.state === "pending"], ["Connected", dvHere], ["Offline", d => d.state === "approved" && !dvHere(d)], ["No longer trusted", d => d.state !== "pending" && d.state !== "approved"]];
  let html = groups.map(([title, is]) => { const g = devs.filter(is); return g.length ? `<div class="dvlab">${title}</div><div class="card dvcard">${g.map(d => dvRow(d, devs, sel)).join("")}</div>` : ""; }).join("");
  html += `<p class="dvhint">${devs.length ? "A new phone asks for trust here too, with its code." : "No phone is trusted yet. In NewExplorer on the iPhone, open My devices and choose Add a PC."}</p>`;
  // This PC's own ID, which the phone shows beside a PC name that two PCs share.
  if (ours) html += `<p class="dvhint">This PC's ID: ${esc(ours)}. A phone shows it beside this PC's name when two PCs have the same name.</p>`;
  return html;
}

/* The page of one device, in parts, so that only what has changed is drawn again. */
const dvLn = (a, b, cls = "", icon = "") => `<div class="dvln">${icon}<span>${a}</span><span class="${cls}">${b}</span></div>`;
function dvStorage(d, off) {
  const l = d.last || {}; if (!l.total) return "";
  const used = Math.min(100, Math.max(0, (1 - (l.free || 0) / l.total) * 100));
  return `<b class="dvbig">${dvBox(d)}</b><div class="dvtrack"><i style="width:${used.toFixed(1)}%"${off ? ' class="off"' : ""}></i></div><small>${dvGB(l.free)} free</small>`;
}
function dvDetails(d) {
  const l = d.last || {}, rows = [];
  if (l.battery != null) rows.push(dvLn("Battery", `${l.battery} %${l.charging ? ", charging" : ""}`));
  if (d.memory_gb) rows.push(dvLn("Memory", `${d.memory_gb} GB`));
  if (l.os) rows.push(dvLn(d.system === "ios" ? "iOS" : d.system === "android" ? "Android" : "System", esc(l.os)));
  if (d.app) rows.push(dvLn("NewExplorer", esc(d.app)));
  if (l.hot) rows.push(dvLn("Temperature", "Hot", "warn"));
  return rows.join("");
}
const DV_SVG = {
  folder: '<path d="M3 7a2 2 0 0 1 2-2h4l2 2.5h8a2 2 0 0 1 2 2V17a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z"/>',
  text: '<rect x="5" y="4.5" width="14" height="16" rx="2.5"/><path d="M9 3h6v3H9zM8.5 11h7M8.5 15h5"/>',
  off: '<path d="M12 3v8M6.5 6.5a8 8 0 1 0 11 0"/>',
  away: '<circle cx="12" cy="12" r="9"/><path d="M3 12h18M12 3c3 3 3.5 6 3.5 9s-.5 6-3.5 9c-3-3-3.5-6-3.5-9s.5-6 3.5-9z"/>'
};
const dvIcon = n => `<svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${DV_SVG[n]}</svg>`;
const dvBtn = (act, label, cls = "gray", icon = "", off = "") => `<button type="button" class="btn ${cls}" data-act="${act}"${off ? ` disabled title="${esc(off)}"` : ""}>${icon}${label}</button>`;
/* Build 87: the folders of this PC that a device may open, each with one of three levels. The engine decides (rules.rs); this only asks for it. */
const DV_LEVEL = { look: "Look and copy", add: "Also add", all: "Everything" };
const DV_LEVELS = "Look and copy changes nothing on this PC. Also add puts new files and folders in. Everything also replaces, renames, moves and deletes.";
const dvLevel = (act, now, of, place = "") => `<div class="awseg wide" role="group" aria-label="What is allowed in ${esc(of)}">${Object.entries(DV_LEVEL).map(([k, t]) => `<button type="button" data-act="${act}" data-level="${k}"${place ? ` data-place="${esc(place)}"` : ""} aria-pressed="${k === now}">${t}</button>`).join("")}</div>`;
// A new device: looking is set already.
const dvPicked = d => DV.level?.[d.pairing_id] || "look";
function dvRules(d) {
  const r = d.rules; if (!r) return "";
  const row = p => `<div class="dvplace${p.there ? "" : " off"}"><span class="dvi">${dvIcon("folder")}</span><div class="dvgrow"><b>${esc(p.name)}</b><small class="dvcut" title="${esc(p.path)}">${p.there ? esc(p.path) : `Not there now · ${esc(p.path)}`}</small>${p.counts !== p.level ? `<small>${DV_LEVEL[p.counts] || "Nothing"} counts, because another folder here lies inside it or around it.</small>` : ""}</div><button type="button" class="dvlink" data-act="place-remove" data-place="${esc(p.id)}" aria-label="Remove ${esc(p.name)}">Remove</button>${dvLevel("level", p.level, p.name, p.id)}</div>`;
  const open = typeof ST !== "undefined" && ST && ST.allow_shared_webdav ? `<small class="warn">“Allow other WebDAV apps” is on, so the shared folder is open to everybody who knows the shared password.</small>` : "";
  return `<h3>Folders on this PC</h3>${r.places.map(row).join("") || `<p class="dvp">This ${dvKind(d)} opens no folder on this PC.</p>`}<div class="dvbtns">${dvBtn("place-add", "Add a folder")}${r.places.some(p => p.shared) ? "" : dvBtn("place-shared", "Add the shared folder")}</div><small>${DV_LEVELS}</small>${open}`;
}
function dvParts(d, asked) {
  const kind = dvKind(d), name = esc(dvName(d)), here = dvHere(d), l = d.last || {}, off = !here && d.state !== "pending", then = dvThen(d, asked), at = then && " · " + then;
  const chip = d.state === "pending" ? "Asks to be trusted" : here ? (d.way === "usb" ? "Connected · Cable" : "Connected · Wi-Fi")
    : d.state !== "approved" ? DV_STATE[d.state](d) : d.paused ? "Disconnected here" : d.seen ? `Last seen ${dvWhen(d.seen)}${d.last_way ? (d.last_way === "usb" ? ", over the cable" : ", over Wi-Fi") : ""}` : "Not seen yet";
  const parts = [["hero", `<div class="dvhero"><span class="dvpic big${off ? " off" : ""}">${phoneSvg(d.shape, 56, off)}</span><div><h2>${name}</h2><div class="dvsub">${esc(d.title || "")}</div><span class="dvchip${here ? " here" : ""}">${esc(chip)}</span></div></div>`]];
  if (d.state === "pending") {
    parts.push(["ask", `<p class="dvp">Is this code on the ${kind} too?</p><b class="tcode">${esc(d.code || "")}</b><div class="dvask"><h3>What it may do in the shared folder</h3>${dvLevel("pick", dvPicked(d), "the shared folder")}<small>${DV_LEVELS} You can change it later.</small></div><div class="dvbtns">${dvBtn("approve", "Approve", "blue")}${dvBtn("decline", "Decline")}</div>`]);
    return parts;
  }
  if (d.state !== "approved") {
    parts.push(["end", `<p class="dvp">${d.state === "legacy" ? `To use this ${kind} again, ask from it and approve here.` : `This ${kind} can't reach this PC with its key any more.`}</p><div class="dvbtns">${dvBtn("forget", "Forget")}</div>`]);
    return parts;
  }
  const may = (d.allow || []).includes("clipboard");
  if (here) {
    parts.push(["buttons", `<div class="dvbtns">${dvBtn("open", "Open files", "blue", dvIcon("folder"), d.active ? "" : "This window shows the files of one phone at a time.")}${dvBtn("write", "Send text", "gray", dvIcon("text"), may ? "" : `Turn on Text in both directions first.`)}${dvBtn("disconnect", "Disconnect", "gray", dvIcon("off"))}</div>`]);
  } else if (d.paused) parts.push(["buttons", `<p class="dvp">It stays trusted, but it can't reach this PC until you choose Connect.</p><div class="dvbtns">${dvBtn("connect", "Connect", "blue")}</div>`]);
  else parts.push(["buttons", `<p class="dvp">Open NewExplorer on this ${kind}, then it connects by itself.</p>`]);
  if (d.text) parts.push(["text", `<div class="dvbox"><span class="dvi">${dvIcon("text")}</span><div class="dvgrow"><b>Text from your ${kind}</b><small class="dvcut">${esc(d.text.begins)}${d.text.chars > d.text.begins.length ? "…" : ""}</small></div><button type="button" class="dvlink" data-act="copy" data-id="${esc(d.text.id)}">Copy</button></div>`]);
  const sw = (act, label) => DV.way ? "Switching…" : `<button type="button" class="dvlink" data-act="${act}">${label}</button>`;
  const cable = d.way === "usb" ? ["In use", "ok"] : d.cable ? [sw("way-usb", "Switch"), ""] : ["Not plugged in", ""];
  const wifi = d.way === "wifi" ? ["In use", "ok"] : d.wifi ? [sw("way-wifi", "Switch"), ""] : ["Not ready", ""];
  const ways = here ? `<div><h3>Connection</h3>${dvLn(d.way === "usb" ? "<b>Cable</b>" : "Cable", ...cable, CONN_ICON.usb)}${dvLn(d.way === "wifi" ? "<b>Wi-Fi</b>" : "Wi-Fi", ...wifi, CONN_ICON.wifi)}${dvLn("Away", awOf(d), "", dvIcon("away"))}</div>` : "";
  const storage = dvStorage(d, off), details = dvDetails(d), places = dvPlaces(d);
  const none = here && (!l.at || then) ? `<p class="dvp">${asked === "older" ? `Update NewExplorer on this ${kind} to see its storage and battery here.` : asked === "not_here" ? `This ${kind} didn't answer. It's asked again in a moment.` : `Asking the ${kind}…`}</p>` : "";
  const shares = here && l.shares ? `<div><h3>Shares with this PC</h3><div>${esc(dvAnd(places) || "Nothing")}</div><small>You change it on the ${kind}.</small></div>` : "";
  parts.push(["facts", `${none}<div class="dvtwo">${ways}${details ? `<div><h3>Details${at}</h3>${details}</div>` : ""}${storage ? `<div><h3>Storage${at}</h3>${storage}</div>` : ""}${shares}</div>`]);
  if (d.rules) parts.push(["rules", `<div class="dvrules">${dvRules(d)}</div>`]);
  parts.push(["may", `<label class="dvln dvmay"><span>Text in both directions<small>Off: no text can go between this PC and this ${kind}. On: only what somebody sends with a tap.</small></span><span class="sw"><input type="checkbox" data-word="clipboard"${may ? " checked" : ""} aria-label="Text in both directions"><span></span></span></label>`]);
  if (awBuilt()) parts.push(["from", `<label class="dvln dvmay"><span>Let in from outside<small>${awMay(d) && !d.away_key ? `Tap Set up on this ${kind} at home, then it gets in while Away is open.` : `On: this ${kind} gets in while Away is open. Off: only at home.`}</small></span><span class="sw"><input type="checkbox" data-word="away"${awMay(d) ? " checked" : ""} aria-label="Let in from outside"><span></span></span></label>`]);
  // Only what a folder allows at home can go from outside too, so the switch stands here once the device gets in at all.
  if (awBuilt() && awMay(d) && d.rules) parts.push(["change", `<label class="dvln dvmay"><span>Change files from outside too<small>Off: from outside it looks, copies and adds at most. On: it may replace, rename, move and delete where a folder allows everything.</small></span><span class="sw"><input type="checkbox" data-outside${d.rules.outside ? " checked" : ""} aria-label="Change files from outside too"><span></span></span></label>`]);
  parts.push(["last", `<div class="dvend">${here || d.paused ? '<button type="button" class="dvred" data-act="revoke">Revoke trust</button>' : `<button type="button" class="dvred" data-act="remove">Remove this ${kind}</button>`}</div>`]);
  return parts;
}
function dvDraw() {
  const devs = DV.devs;
  if (!devs.some(d => d.pairing_id === DV.sel)) { DV.sel = (devs.find(d => d.state === "pending") || devs.find(dvHere) || devs[0] || {}).pairing_id || ""; }
  const list = dvListHtml(devs, DV.sel, shortId((ST && ST.lan_fingerprint) || ""));
  if (list.replace(/ph\d+/g, "") !== DV.list) { DV.list = list.replace(/ph\d+/g, ""); const f = document.activeElement?.closest?.(".dvrow")?.dataset.pid; dvList.innerHTML = list; if (f) dvList.querySelector(`[data-pid="${CSS.escape(f)}"]`)?.focus(); }
  const d = devs.find(x => x.pairing_id === DV.sel);
  dvPage.hidden = !d; if (!d) { dvPage.replaceChildren(); DV.parts = []; return; }
  const parts = dvParts(d, DV.asked[d.pairing_id]?.said).map(([k, html]) => [d.pairing_id + k, html, html.replace(/ph\d+/g, "")]);
  // The same parts in the same order: only the ones with other words are drawn again.
  if (parts.length === DV.parts.length && parts.every((p, i) => p[0] === DV.parts[i][0])) parts.forEach((p, i) => { if (p[2] !== DV.parts[i][1]) { dvPage.children[i].innerHTML = p[1]; } });
  else dvPage.innerHTML = parts.map(p => `<div>${p[1]}</div>`).join("");
  DV.parts = parts.map(p => [p[0], p[2]]);
}
function trustRender(j) {
  DV.devs = j.devices || [];
  for (const d of DV.devs) if (d.text && dvTaken.has(d.text.id)) { dvTake(d.pairing_id, d.text.id); d.text = null; d.new_texts--; }
  trustNote.hidden = !j.notice; trustNote.textContent = j.notice || "";
  const asks = DV.devs.filter(d => d.state === "pending");
  navs.find(n => n.dataset.nav === "devices").classList.toggle("navnew", asks.length > 0);
  // Somebody asks while another page is open: said once. A text has its own bar.
  for (const d of asks) {
    const key = d.pairing_id + d.code;
    if (DV.told.has(key)) continue; DV.told.add(key);
    if (cur !== "devices") toast("warn", `${dvName(d)} asks to be trusted, in My devices`);
  }
  dvDraw(); homeDevices(); awDraw(); txDraw();
}
// Build 76 review (B76-17): the same short ID as the Companion's `trust::short_id`.
function shortId(stable) { return String(stable).replace(/[^A-Za-z0-9]/g, "").slice(0, 4).toUpperCase(); }
async function trustLoad() {
  if (DV.busy) return;
  try { trustRender(await api("/_nx_ui/trust")); } catch (e) {}
}
// A phone is asked for its details when its page or the card on Home opens, and every 30 seconds while it can be seen.
async function dvAsk() {
  if (document.hidden || DV.busy) return;
  const d = cur === "devices" ? DV.devs.find(x => x.pairing_id === DV.sel) : cur === "home" ? DV.devs.find(x => x.active && dvHere(x)) : null;
  if (!d || !dvHere(d)) return;
  const was = DV.asked[d.pairing_id], now = Date.now();
  if (was && (was.on || now - was.at < (was.said === "not_here" ? 6000 : 30000))) return;
  const mine = DV.asked[d.pairing_id] = { at: now, on: true, said: was?.said };
  try { const j = await api("/_nx_ui/trust/details", { method: "POST", json: { pairing_id: d.pairing_id } }); mine.said = j.details; mine.on = false; if (!DV.busy) trustRender(j); }
  catch (e) { mine.on = false; }
}
function dvOpen(pid) { if (pid) DV.sel = pid; dvDraw(); dvAsk(); }
function trustRunning() { return [...TRM.values()].some(r => !r.gone && ACTIVE.has(r.t.state)); }
dvList.addEventListener("click", e => { const r = e.target.closest(".dvrow"); if (r) { sfx("sel"); dvOpen(r.dataset.pid); } });
dvPage.addEventListener("click", async e => {
  const b = e.target.closest("[data-act]"); if (!b || DV.busy) return;
  const act = b.dataset.act, d = DV.devs.find(x => x.pairing_id === DV.sel); if (!d) return;
  const pid = d.pairing_id, name = dvName(d), kind = dvKind(d);
  if (act === "open") { go("files"); return; }
  if (act === "write") { txOpen(pid, b); return; }
  if (act === "way-usb" || act === "way-wifi") { dvSwitch(act.slice(4)); return; }
  if (act === "copy") { dvCopy(d, b.dataset.id); return; }
  if (act === "pick") { DV.level[pid] = b.dataset.level; dvDraw(); dvPage.querySelector(`[data-act="pick"][data-level="${b.dataset.level}"]`)?.focus(); return; }
  if (act === "level" || act.startsWith("place-")) { dvPlace(d, act, b); return; }
  const running = d.connected && trustRunning() ? `\nA transfer is running now and will stop.` : "";
  if ((act === "revoke" || act === "remove") && !(await confirmDlg(act === "revoke" ? `Revoke trust for ${name}?` : `Remove ${name}?`,
    `${name} can no longer reach this PC with its key, and its links end now. The ${kind} is told the next time it connects.${running}\nIt can still open this PC's shared folder with the Wi-Fi pairing code or a cable until you change the shared password.`, act === "revoke" ? "Revoke" : "Remove"))) return;
  if (act === "disconnect" && !(await confirmDlg(`Disconnect ${name}?`, `${name} stays trusted, but it can't reach this PC until you choose Connect.${running}`, "Disconnect"))) return;
  if (act === "forget" && !(await confirmDlg(`Forget ${name}?`, `It leaves this list. To trust it again, ask from the ${kind} and approve here.`, "Forget"))) return;
  DV.busy = true; b.disabled = true;
  try {
    let j;
    for (const action of act === "remove" ? ["revoke", "forget"] : [act]) j = await api("/_nx_ui/trust", { method: "POST", json: { action, pairing_id: pid, ...(action === "approve" ? { level: dvPicked(d) } : {}) } });
    trustRender(j);
    const said = { approve: `${name} is trusted`, decline: "Request declined", revoke: `Trust for ${name} revoked`, remove: `${name} removed`, disconnect: `${name} disconnected`, connect: `${name} can connect again`, forget: `${name} forgotten` }[act];
    if (said) toast("ok", said);
  } catch (err) { fail(err, "Couldn't change trust"); }
  finally {
    DV.busy = false; b.disabled = false; trustLoad();
    // Build 76 review (B76-17): revoking or disconnecting the iPhone in use closes a picture of it in the
    // viewer, also when the change holds but couldn't be saved.
    if (["revoke", "remove", "disconnect"].includes(act) && d.connected && (vItem || vFiles)) closeViewer();
  }
});
/* Build 87: one change of the folders of a device. Less counts at once, also for a copy that runs. */
async function dvPlace(d, act, b) {
  const json = { pairing_id: d.pairing_id, place: b.dataset.place }, { level } = b.dataset;
  if (act === "level") { if (b.getAttribute("aria-pressed") === "true") return; Object.assign(json, { action: "place-level", level }); }
  else if (act === "place-remove") json.action = act;
  else {
    Object.assign(json, { action: "place-add", level: "look" });
    if (act === "place-add") { json.folder = await pickFolder(`A folder that ${dvName(d)} may open`); if (!json.folder) return; }
  }
  if (DV.busy) return; DV.busy = true;
  try { trustRender(await api("/_nx_ui/trust", { method: "POST", json })); sfx("sel"); if (act === "level") dvPage.querySelector(`[data-level="${level}"][data-place="${CSS.escape(json.place)}"]`)?.focus(); }
  catch (err) { fail(err, "Couldn't change the folders"); }
  finally { DV.busy = false; trustLoad(); }
}
dvPage.addEventListener("change", async e => {
  const w = e.target.dataset.word, outside = "outside" in e.target.dataset; if (!(w || outside) || DV.busy) return;
  const pid = DV.sel, json = outside ? { action: "outside", on: e.target.checked } : { action: e.target.checked ? "allow" : "deny", word: w }; DV.busy = true;
  try { const j = await api("/_nx_ui/trust", { method: "POST", json: { ...json, pairing_id: pid } }); DV.parts = DV.parts.map(p => ["may", "from", "change"].some(k => p[0] === pid + k) ? [p[0], ""] : p); trustRender(j); }
  catch (err) { e.target.checked = !e.target.checked; fail(err, "Couldn't change that"); }
  finally { DV.busy = false; }
});
/* Text: it is new until Windows has it or somebody has looked at the list, and the engine is told so until it knows. Build 87: it stays in the
   list for one hour, so it can be copied again. */
const dvTaken = new Set();
async function dvTake(pid, id) {
  dvTaken.add(id);
  try { await api("/_nx_ui/clipboard/taken", { method: "POST", json: { pairing_id: pid, id } }); } catch (e) {}
}
async function dvCopy(d, id) {
  try {
    const { text } = await api("/_nx_ui/clipboard/copy", { method: "POST", json: { pairing_id: d.pairing_id, id } });
    await navigator.clipboard.writeText(text);
    await dvTake(d.pairing_id, id);
    toast("ok", "Copied"); sfx("copy");
  } catch (e) { fail(e, "Couldn't copy the text"); }
  trustLoad();
}

/* ================= TEXTS ================= */
/* Build 87: the last ten of each direction stay for one hour, only in the memory of the engine. The button at the bottom left opens the list on
   every page, and a bar on every page says that a new one has come. */
const txBtn = $("#txBtn"), txBar = $("#txBar"), txScrim = $("#txScrim"), txList = $("#txList"), txTo = $("#txTo"), txText = $("#txText");
/* `to`, `name`: the device that the text in the field is for. `auto`: it was the only one, nobody tapped it. `begun`: something stands in the field.
   `draft`: the text in the field, as one thing, with the number that it is sent under. `kept`: texts that were begun for other devices. `asked` and `shown` count the questions for the list, so that an older answer is known. */
const TX = { open: false, to: "", name: "", auto: false, begun: false, draft: null, kept: [], hidden: new Set(), bar: "", rows: "", who: "", from: null, hide: 0, asked: 0, shown: 0, texts: [] };
const TX_LIFE = 3600_000;
txBtn.innerHTML = dvIcon("text");
const txMay = d => d.state === "approved" && dvHere(d) && (d.allow || []).includes("clipboard");
/* For an empty field the only one is chosen already, and with several somebody chooses. One that has gone isn't replaced by another. */
function txChosen(devs, to) { const can = devs.filter(txMay); return to ? can.find(d => d.pairing_id === to) || null : can.length === 1 && !TX.begun ? can[0] : null; }
/* A text belongs to the device that stands there when its first letter is written, also when that one goes, when another one comes and after Close.
   Only a tap gives it to another one. */
function txMeant() {
  const written = !!txText.value.trim();
  if (!written && TX.auto) { TX.to = ""; TX.auto = false; }
  if (written && !TX.begun && !TX.to) { const d = txChosen(DV.devs, ""); if (d) { TX.to = d.pairing_id; TX.name = dvName(d); TX.auto = true; } }
  TX.begun = written; TX.draft = written ? TX.draft || { item: null } : null;
}
/* Somebody has chosen this device. In an empty field the text comes back that was begun for it, the newest one first. */
function txFor(pid) {
  const d = DV.devs.find(x => x.pairing_id === pid), kept = TX.kept.findLast(k => k.to === pid);
  TX.to = pid; TX.auto = false; TX.name = d ? dvName(d) : kept?.name || "";
  if (kept && !TX.begun) { txText.value = kept.text; TX.begun = true; TX.draft = kept.draft; TX.kept = TX.kept.filter(k => k !== kept); }
}
const txAgo = sec => sec < 60 ? "just now" : `${Math.floor(sec / 60)} min ago`;
const txBegins = t => esc(t.begins) + (t.chars > t.begins.length ? "…" : "");
function txRows(list) {
  return list.map(t => `<div class="txrow"><div class="txgrow"><small>${t.mine ? "To" : "From"} ${esc(t.name || "your phone")} · ${txAgo(t.ago)}</small><p>${txBegins(t)}</p></div><button type="button" class="dvlink" data-tx="copy" data-pid="${esc(t.pairing_id)}" data-id="${esc(t.id)}">Copy</button></div>`).join("")
    || `<p class="dvp">No texts now. Each one stays here for one hour.</p>`;
}
function txWho(devs, to) {
  const can = devs.filter(txMay), one = txChosen(devs, to);
  if (!can.length && to && TX.begun) return `For ${esc(TX.name || "another device")}, which can’t get it now.`;
  if (!can.length) return devs.some(d => d.state === "approved" && dvHere(d)) ? "To send a text, turn on “Text in both directions” on the page of the device in My devices." : "No device is here now.";
  if (can.length === 1 && one) return `To ${esc(dvName(one))}`;
  // The text waits for its own device. The others are there to tap.
  const waits = to && !one ? `<p class="dvp">For ${esc(TX.name || "another device")}, which can’t get it now.</p>` : "";
  return waits + `<div class="awseg wide" role="group" aria-label="Send to">${can.map(d => `<button type="button" data-tx="to" data-pid="${esc(d.pairing_id)}" aria-pressed="${d === one}">${esc(dvName(d))}</button>`).join("")}</div>`;
}
function txBarHtml(d) {
  return `<div class="txgrow"><b>Text from ${esc(dvName(d))}</b><small>${txBegins(d.text)}</small></div><button type="button" class="btn blue sm" data-tx="copy" data-pid="${esc(d.pairing_id)}" data-id="${esc(d.text.id)}">Copy</button><button type="button" class="btn gray sm" data-tx="show">Show</button><button type="button" class="dvlink" data-tx="later" data-id="${esc(d.text.id)}" aria-label="Close">×</button>`;
}
/* After each answer of the engine about the devices. Only what has changed is drawn again. The bar shows only the newest text of a device. Its older
   ones are in the list, and the sign stays while nobody has seen them. */
function txDraw() {
  const isNew = d => d.text && !dvTaken.has(d.text.id), news = DV.devs.filter(isNew).sort((a, b) => a.text.ago - b.text.ago);
  const sign = DV.devs.some(d => isNew(d) || d.new_texts > (d.text ? 1 : 0));
  txBtn.classList.toggle("new", sign); txBtn.title = sign ? "Texts, a new one has come" : "Texts"; txBtn.setAttribute("aria-label", txBtn.title);
  const d = TX.open ? null : news.find(x => !TX.hidden.has(x.text.id)), bar = d ? txBarHtml(d) : "";
  if (bar !== TX.bar) { TX.bar = bar; txBar.innerHTML = bar; txBar.hidden = !bar; }
  if (!TX.open) return;
  txMeant();
  const who = txWho(DV.devs, TX.to);
  if (who !== TX.who) { TX.who = who; txTo.innerHTML = who; }
  txScrim.querySelector('[data-tx="send"]').disabled = !txChosen(DV.devs, TX.to);
  txLoad();
}
/* A list that stands behind another window hasn't been looked at. An answer that is older than what stands there, than Clear or than Close is left
   out. */
async function txLoad() {
  const seen = !document.hidden && document.hasFocus(), turn = ++TX.asked;
  try {
    const { texts } = seen ? await api("/_nx_ui/clipboard/seen", { method: "POST" }) : await api("/_nx_ui/clipboard/list");
    if (turn > TX.shown) txShow(texts, turn);
  } catch (e) {}
}
/* `turn`: without it everything that was asked until now is old. */
function txShow(texts, turn = TX.asked) {
  TX.shown = turn; TX.texts = (texts || []).map(t => ({ ...t, end: Date.now() + TX_LIFE - t.ago * 1000 })); txPut(txRows(TX.texts));
}
function txPut(rows) {
  txScrim.querySelector('[data-tx="clear"]').disabled = !TX.texts.length;
  if (rows !== TX.rows) { TX.rows = rows; txList.innerHTML = rows; }
}
/* After its hour a text goes here too, also when the engine doesn't answer or this window is hidden and asks nothing. */
function txOld() {
  const now = Date.now(), left = TX.texts.filter(t => t.end > now);
  if (left.length < TX.texts.length) { TX.texts = left; txPut(txRows(left)); }
  const over = DV.devs.filter(d => d.text && (d.text.end ||= now + TX_LIFE - d.text.ago * 1000) <= now);
  if (over.length) { over.forEach(d => { d.text = null; d.new_texts = 0; }); txDraw(); dvDraw(); }
}
function txOpen(pid = "", from = null) {
  clearTimeout(TX.hide); TX.open = true; TX.from = from; txMeant();
  // "Send text" on the page of another device begins a text of its own. The one that was begun waits for its device.
  if (TX.begun && pid && TX.to && pid !== TX.to) { TX.kept.push({ to: TX.to, text: txText.value, name: TX.name, draft: TX.draft }); txText.value = ""; TX.begun = false; TX.draft = null; }
  if (pid) txFor(pid); else if (!TX.begun) txFor(TX.kept.at(-1)?.to || "");
  if (!TX.rows) txPut(`<p class="dvp">One moment…</p>`);
  txScrim.hidden = false; requestAnimationFrame(() => txScrim.classList.add("on")); txDraw(); txText.focus();
}
/* Nothing of the list stays behind the closed page. The text that was begun does. */
function txClose() {
  txMeant(); TX.open = false; TX.texts = []; TX.shown = TX.asked; txPut(""); txScrim.classList.remove("on"); TX.hide = setTimeout(() => { txScrim.hidden = true; }, 220);
  TX.from?.isConnected && TX.from.focus(); TX.from = null; trustLoad();
}
async function txPaste() {
  // Windows can ask first whether this window may read. The text is for what stands there now, and not for what stands there then.
  txMeant(); const { draft, to } = TX, only = to ? null : txChosen(DV.devs, "");
  let text = ""; try { text = await navigator.clipboard.readText(); } catch (e) { txText.focus(); toast("warn", "Press Ctrl+V to paste"); return; }
  if (!text) { toast("warn", "There is no text to paste"); return; }
  if (TX.draft !== draft || TX.to !== to) { toast("warn", "Something else stands there now. Press Paste again."); return; }
  if (only && !TX.to) { TX.to = only.pairing_id; TX.name = dvName(only); TX.auto = true; }
  txText.setRangeText(text, txText.selectionStart, txText.selectionEnd, "end"); txDraw(); txText.focus();
}
async function txSend() {
  txMeant();
  const d = txChosen(DV.devs, TX.to), text = txText.value; if (!d) return; if (!text.trim()) { txText.focus(); return; }
  // The same text keeps its number until it has arrived, so a second try never shows it twice.
  const draft = TX.draft;
  if (!draft.item || draft.item.text !== text || draft.item.pid !== d.pairing_id) draft.item = { text, pid: d.pairing_id, id: [...crypto.getRandomValues(new Uint8Array(16))].map(b => b.toString(16).padStart(2, "0")).join("") };
  const b = txScrim.querySelector('[data-tx="send"]'), item = draft.item; b.disabled = true;
  try {
    await api("/_nx_ui/clipboard/send", { method: "POST", json: { pairing_id: d.pairing_id, id: item.id, text } });
    if (draft.item === item) draft.item = null;
    // Only the text that has arrived goes, also when it was put aside meanwhile. What was written since, or is for another device now, stays.
    if (TX.draft !== draft) TX.kept = TX.kept.filter(k => k.draft !== draft || k.text !== text);
    else if (txText.value === text && TX.to === d.pairing_id) { txText.value = ""; txMeant(); }
    toast("ok", `Sent to ${dvName(d)}`);
  }
  catch (e) { fail(e, "Couldn't send the text"); }
  finally { b.disabled = false; txDraw(); }
}
async function txClick(e) {
  if (e.target === txScrim) { txClose(); return; }
  const b = e.target.closest("[data-tx]"); if (!b) return;
  const act = b.dataset.tx, id = b.dataset.id, pid = b.dataset.pid;
  if (act === "copy") { await dvCopy({ pairing_id: pid }, id); return; }
  if (act === "show") { txOpen(); return; }
  if (act === "later") { TX.hidden.add(id); txDraw(); return; }
  if (act === "to") { txMeant(); txFor(pid); txDraw(); txText.focus(); return; }
  if (act === "close") { txClose(); return; }
  if (act === "paste") { txPaste(); return; }
  if (act === "send") { txSend(); return; }
  if (act === "clear") { try { txShow((await api("/_nx_ui/clipboard/clear", { method: "POST" })).texts); } catch (err) { fail(err, "Couldn't clear the texts"); } }
}
txBtn.addEventListener("click", () => txOpen("", txBtn));
txText.addEventListener("input", txMeant);
for (const box of [txBar, txScrim]) box.addEventListener("click", txClick);
// No key in this window reaches the page behind it.
txScrim.addEventListener("keydown", e => { e.stopPropagation(); if (e.key === "Escape") txClose(); if (e.key === "Enter" && (e.ctrlKey || e.metaKey) && e.target === txText) { e.preventDefault(); txSend(); } });

/* The other way. The old one stays in use until the new one works. The phone is asked over Wi-Fi first, and when Wi-Fi is about to go that
   takes some seconds: so the tap is seen at once, and a second one does nothing. */
async function dvSwitch(way) {
  if (DV.way) return;
  const words = way === "wifi" ? "Connecting over Wi-Fi…" : "Going back to the cable…", over = () => { DV.way = ""; dvDraw(); };
  DV.way = way; dvDraw(); toast("warn", words); clearTimeout(toastT);
  try { await api("/_nx_ui/way", { method: "POST", json: { way } }); toast("warn", words); setTimeout(() => { over(); pollStatus(); trustLoad(); }, 1500); }
  catch (e) { over(); fail(e); }
}

/* ================= HOME ================= */
/* Build 87: from top to bottom: Away, the devices that are here (one row each), the drives with their free space, the pinned folders, and the copies
   while something runs or has just ended. Everything else about a device stands on its page. */
const devName = $("#devName"), homeOthers = $("#homeOthers"), homeNone = $("#homeNone"), homeDrives = $("#homeDrives"), homePins = $("#homePins");
function homeBtns(d, state) {
  const on = state === "wifi" || state === "usb", may = d && (d.allow || []).includes("clipboard");
  const no = on ? "" : state === "warn" ? "Reconnecting…" : state === "lock" ? "Enter the PIN first." : state === "other" ? "This window shows the files of one phone at a time." : "Its files can't be opened here now.";
  // A phone without a page came in with the PIN. While it waits for that, the words of its row say what to do.
  if (!d) return on || state === "warn" ? dvBtn("open", "Open files", "blue", dvIcon("folder"), no) + (on ? dvBtn("pin-end", "Disconnect", "gray", dvIcon("off")) : "") : "";
  return dvBtn("open", "Open files", "blue", dvIcon("folder"), no) + dvBtn("write", "Send text", "gray", dvIcon("text"), may ? "" : "Turn on Text in both directions first, on the page of this device.");
}
const homeWho = d => `<button type="button" class="hmwho" data-act="page" title="${esc(dvName(d))}"><span class="dvpic">${phoneSvg(d.shape, 40)}</span><span class="dvgrow"><b>${esc(dvName(d))}</b><small>${esc(dvModel(d))}</small></span></button>`;
const homeRow = (d, state) => `<section class="card hmdev" data-pid="${esc(d.pairing_id)}"><div class="hmline">${homeWho(d)}<span class="hmchip">${esc(dvWay(d))}</span><div class="dvbtns">${homeBtns(d, state)}</div></div></section>`;
let homeSig = "";
function homeAgain() { homeSig = ""; homeDevices(); }
function homeDevices() {
  const here = DV.devs.filter(dvHere), d = here.find(x => x.active), sig = JSON.stringify([shown, here.map(x => [x.pairing_id, x.active, dvName(x), dvModel(x), dvWay(x), x.shape, x.allow])]);
  if (sig === homeSig) return; homeSig = sig; navShow();
  const linked = shown === "wifi" || shown === "usb", others = here.filter(x => x !== d);
  // The phone of this window. One that only uses the shared folder is in the list already when it's trusted.
  devCard.hidden = !shown || shown === "off" || shown === "share" && others.length > 0;
  devCard.dataset.pid = d ? d.pairing_id : ""; $("#devOpen").disabled = !d;
  devName.textContent = d ? dvName(d) : "iPhone"; devPic.innerHTML = phoneSvg(d && d.shape, 40, !linked);
  if (d && linked && dvModel(d)) devNote.textContent = dvModel(d);
  $("#devBtns").innerHTML = homeBtns(d, shown);
  homeOthers.innerHTML = others.map(x => homeRow(x, d ? "other" : shown)).join("");
  homeNone.hidden = !shown || !devCard.hidden || here.length > 0;
}
/* The drives, as on This PC, with the space that is free. */
function homeDrivesDraw() {
  const box = $(".drives", homeDrives), f = document.activeElement?.closest?.("#homeDrives .drive")?.dataset.path;
  homeDrives.hidden = !ROOTS.drives.length;
  box.innerHTML = $$(".drive", drivesEl).filter(c => c.dataset.path).map(c => { const x = c.cloneNode(true); x.classList.remove("rise"); return x.outerHTML; }).join("");
  ROOTS.drives.forEach((d, i) => { $(".meta", box.children[i]).textContent = d.total ? `${fmtSize(d.free)} free of ${fmtSize(d.total)}` : "Not ready"; });
  if (f) $$(".drive", box).find(c => c.dataset.path === f)?.focus();
}
/* The pinned folders. Only their paths are kept, and whether one is there is asked when Home comes up. */
const HP = { there: new Map(), now: null };
const pinsOf = () => (Array.isArray(UIS.pins) ? UIS.pins.filter(p => p && typeof p === "string") : []);
const pinSame = (a, b) => a.toLowerCase() === b.toLowerCase();
const pinned = path => pinsOf().some(p => pinSame(p, path));
function pinSet(path, on) {
  UIS.pins = pinsOf().filter(p => !pinSame(p, path)); if (on) { UIS.pins.push(path); HP.there.set(path, true); }
  persist(); homePinsDraw(); toast("ok", on ? `${baseName(path)} is on Home now` : `${baseName(path)} is no longer on Home`);
}
function homePin(path) {
  const gone = HP.there.get(path) === false, at = parentOf(path) || path;
  return `<button type="button" class="card hmpin${gone ? " off" : ""}" data-path="${esc(path)}" title="${esc(path)}"><span class="dvi">${dvIcon("folder")}</span><span class="dvgrow"><b class="dvcut">${esc(baseName(path))}</b><small class="dvcut">${gone ? "Not there now · " : ""}${esc(at)}</small></span></button>`;
}
function homePinsDraw() {
  const pins = pinsOf(), box = $(".hmpins", homePins), html = pins.map(homePin).join("");
  homePins.hidden = !pins.length; if (html === HP.html) return;
  const f = document.activeElement?.closest?.(".hmpin")?.dataset.path; HP.html = html; box.innerHTML = html;
  if (f) $$(".hmpin", box).find(c => c.dataset.path === f)?.focus();
}
function pinsLook() {
  // With nothing to ask it ends at once, so its end is written down after it, and not inside.
  return HP.now ||= (async () => {
    const paths = pinsOf();
    try { if (paths.length) { const { there } = await api("/_nx_ui/pc/there", { method: "POST", json: { paths } }); paths.forEach((p, i) => HP.there.set(p, there[i] !== false)); } } catch (e) {}
    homePinsDraw();
  })().finally(() => { HP.now = null; });
}
function homeLook() { if (cur === "home" && !document.hidden) { rootsLoad(); pinsLook(); } }
async function homeOpen(path, pin) {
  if (pin && HP.there.get(path) === false) { await pinsLook(); if (HP.there.get(path) === false) { toast("warn", `${baseName(path)} isn't there now`); return; } }
  const p = commandPane(); if (!p) return;
  go("thispc"); nav(p, path, 1, true);
}
homeMain.addEventListener("click", e => {
  const b = e.target.closest("[data-act]"), pid = e.target.closest(".hmdev")?.dataset.pid, drive = e.target.closest(".drive"), pin = e.target.closest(".hmpin");
  if (drive) { homeOpen(drive.dataset.path); return; }
  if (pin) { homeOpen(pin.dataset.path, true); return; }
  if (e.target.closest("#homeAdd")) { settingsTab("conn", true); go("settings"); return; }
  if (!b) return;
  if (b.dataset.act === "open") go("files");
  if (b.dataset.act === "write") txOpen(pid, b);
  if (b.dataset.act === "pin-end") pinEnd();
  if (b.dataset.act === "page" && pid) { go("devices"); dvOpen(pid); }
});
homeDrives.addEventListener("keydown", e => { const c = e.target.closest(".drive"); if (c && (e.key === "Enter" || e.key === " ")) { e.preventDefault(); c.click(); } });
homePins.addEventListener("contextmenu", e => {
  const pin = e.target.closest(".hmpin"); if (!pin) return; e.preventDefault(); closeMenu();
  const path = pin.dataset.path, m = document.createElement("div"), wr = ws.getBoundingClientRect(), r = pin.getBoundingClientRect(); m.className = "menu"; m.setAttribute("role", "menu");
  m.innerHTML = MB("open", "Open") + "<hr>" + MB("unpin", "Remove from Home");
  // From the keyboard the menu has no place of its own, so it opens at the folder.
  placeMenu(m, (e.clientX || r.left + 20) - wr.left, (e.clientY || r.top + 20) - wr.top);
  m.addEventListener("click", ev => { const a = ev.target.closest("button")?.dataset.a; if (!a) return; closeMenu(); if (a === "open") homeOpen(path, true); else pinSet(path, false); });
});
function dvModel(d) { const os = d.last && d.last.os; return [d.title, os ? (d.system === "ios" ? "iOS " : "") + os : ""].filter(Boolean).join(" · "); }

setInterval(() => { txOld(); if (!document.hidden) { trustLoad(); dvAsk(); } }, 3000);
onShow.devices = () => { trustLoad(); dvDraw(); dvAsk(); };
onShow.home = () => { trustLoad(); dvAsk(); homeLook(); };
addEventListener("focus", homeLook);
trustLoad().then(dvAsk);

/* ================= AWAY ================= */
/* Build 86: the way in from outside is one for all phones, so it stands once: a card across the top of My devices, and one on Home.
   Which phone may come in stands on the page of that phone. The engine says `built: false` when it has no way in,
   as a Companion that was started with a command. Then none of this is shown, and the page of a phone says "Build 86". */
const awTop = $("#awTop", pages.devices), awHome = $("#awHome", homeMain), awScrim = $("#awScrim", ws), awAsk = $("#awAsk", ws);
const AW = { ask: "", asked: 0, hours: 12, until: 0, dlg: "", back: false, by: "name", port: false, busy: false, from: null };
const AW_SHARED = "Your provider shares one address between many homes. Calls from outside can't come in.";
const AW_DYNU = {
  asking: ["Asking Dynu…", ""], good: ["Up to date at Dynu", ""],
  bad_login: ["", "Dynu didn't take the name or the password. Type them again."], no_such_name: ["", "Dynu doesn't know this name. Look at it again."],
  blocked: ["", "Dynu takes no more updates for this name now. Your page at Dynu says why."],
  later: ["", "Dynu can't be reached now. This PC asks again in 10 minutes."], no_answer: ["", "Dynu can't be reached now. This PC asks again in 10 minutes."]
};
function awState() { return (ST && ST.away) || { built: false }; }
function awBuilt() { return !!awState().built; }
function awMay(d) { return d.state === "approved" && !d.paused && (d.allow || []).includes("away"); }
/* Allowed is not enough: without its key a phone can't come in. */
const awComes = d => awMay(d) && !!d.away_key;
function awOf(d) { return !awBuilt() ? "Build 86" : !awMay(d) ? "Not allowed" : !d.away_key ? "Not set up" : awState().open ? "Ready" : "Closed"; }
/* The same words as the engine's `shared`, said while somebody types. */
function awShared(typed) {
  const m = /^\s*(\d{1,3})\.(\d{1,3})\./.exec(typed); if (!m) return false;
  const a = +m[1], b = +m[2]; return a === 10 || (a === 192 && b === 168) || (a === 172 && b >= 16 && b <= 31) || (a === 100 && b >= 64 && b <= 127);
}
function awClock(ms, now = new Date()) {
  const t = new Date(ms), day = x => new Date(x.getFullYear(), x.getMonth(), x.getDate()), ahead = Math.round((day(t) - day(now)) / 864e5);
  const clock = t.toLocaleTimeString([], { hour: "numeric", minute: "2-digit" });
  return ahead === 0 ? "today, " + clock : ahead === 1 ? "tomorrow, " + clock : t.toLocaleDateString([], { day: "numeric", month: "long" }) + ", " + clock;
}
/* The engine says how long, and each answer takes a moment. So the time that is shown moves only when it is another one. */
function awUntil(s) { const at = Date.now() + s.left * 1000; if (Math.abs(at - AW.until) > 4000) AW.until = at; return awClock(AW.until); }
const awOpen = s => s.always ? "Away is open" : "Away is open until " + esc(awUntil(s));
const awGlobe = n => `<svg width="${n}" height="${n}" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${DV_SVG.away}</svg>`;
const awTile = open => `<span class="awic${open ? " open" : ""}">${awGlobe(24)}</span>`;
const awLink = (act, label) => `<button type="button" class="dvlink awl" data-aw="${act}">${label}</button>`;
const awBtn = (act, label, cls = "blue") => `<button type="button" class="btn ${cls}" data-aw="${act}">${label}</button>`;
const awFact = (title, value, more = "") => `<div><h3>${title}</h3><b class="dvmid${value.length > 18 ? " long" : ""}">${value}</b>${more ? `<small>${more}</small>` : ""}</div>`;
/* What needs a look, one line each: why it stays closed, another address of this PC at home, and what Dynu didn't take. */
function awNotes(s) {
  const out = [];
  if (!s.open && !s.waits && s.notice) out.push(esc(s.notice));
  if (s.home_changed && s.home) out.push(`This PC has another address at home now: <b>${esc(s.home)}</b>. Change it in the router's rule. ${awLink("help", "Router help")}`);
  const dynu = s.open && AW_DYNU[s.dynu]; if (dynu && dynu[1]) out.push(esc(dynu[1]));
  return out.map(t => `<p class="awnote">${t}</p>`).join("");
}
function awCard(s, devs) {
  if (!s.built) return "";
  const notes = awNotes(s);
  // Build 87: after a restart its port is still taken. What was chosen stays, and Close now ends it.
  if (s.waits) return `<section class="card aw"><div class="awline">${awTile()}<div class="dvgrow"><b class="awh">Away waits for its port</b><small>${esc(s.notice)} ${awLink("help", "Router help")}</small></div>${awBtn("close", "Close now")}</div>${notes}</section>`;
  if (!s.open) return `<section class="card aw"><div class="awline">${awTile()}<div class="dvgrow"><b class="awh">Away is closed</b><small>Nobody gets in from outside. ${awLink("help", "Router help")}</small></div><div class="awseg" role="group" aria-label="How long">${[[12, "12 hours"], [168, "7 days"], ["always", "Always"]].map(([h, t]) => `<button type="button" data-aw="hours" data-h="${h}" aria-pressed="${AW.hours === h}">${t}</button>`).join("")}</div>${awBtn("open", "Open")}</div>${notes}</section>`;
  const may = devs.filter(awComes).map(d => esc(dvName(d))), last = s.last_use, who = last && devs.find(d => d.pairing_id === last.pairing), when = last && dvWhen(last.at);
  const good = (AW_DYNU[s.dynu] || [""])[0], where = s.name || s.address;
  return `<section class="card aw open"><div class="awline">${awTile(true)}<div class="dvgrow"><b class="awh">${awOpen(s)}</b><small>${s.always ? "It stays open until you close it, also after a restart." : "Then it closes by itself."}</small></div>${awBtn("close", "Close now")}</div>${notes}
    <div class="dvfacts awfacts">${awFact("May come in", may.length ? dvAnd(may) : "Nobody yet", may.length ? "" : "You allow a phone on its page.")}${awFact("Last use", last ? when[0].toUpperCase() + when.slice(1) : "Not yet", who ? esc(dvName(who)) : "")}${awFact(s.name ? "Name and port" : "Address and port", where ? esc(where) : "Not typed yet", `Port ${+s.port} · ${awLink("name", where ? "Change" : "Type it")}${good ? `<br>${good}` : ""}`)}${awFact("Kept out today", String(+s.kept_out || 0))}</div></section>`;
}
function awHomeCard(s, devs) {
  if (!s.built) return "";
  const may = devs.filter(awComes).map(d => esc(dvName(d)));
  return `<section class="card aw one${s.open ? " open" : ""}"><div class="awline">${awTile(s.open)}<div class="dvgrow"><b class="awh">${s.open ? awOpen(s) : s.waits ? "Away waits for its port" : "Away is closed"}</b><small>${s.waits ? esc(s.notice) : !s.open ? "Nobody gets in from outside." : may.length ? dvAnd(may) + " may come in from outside." : "No phone is set up to come in yet."}</small></div>${s.open || s.waits ? awBtn("close", "Close now") : awLink("devices", "Open ›")}</div></section>`;
}
/* The window for the address: a name at Dynu, or the address as the router shows it. */
function awNameDlg(s, by) {
  const field = (id, label, more, attrs) => `<label class="awfld"><span><b>${label}</b><small>${more}</small></span><input id="${id}" class="awin" autocomplete="off" spellcheck="false" ${attrs}></label>`;
  return `<div class="dlg awname scroll-y" role="dialog" aria-modal="true" aria-labelledby="awT"><h3 id="awT">Address from outside</h3><p>How a phone finds this PC when it's away from home.</p>
    <div class="awseg wide" role="group" aria-label="A name or the address">${[["name", "A name"], ["address", "The address"]].map(([k, t]) => `<button type="button" data-aw="by" data-by="${k}" aria-pressed="${by === k}">${t}</button>`).join("")}</div>
    ${by === "name" ? `<p class="awwhy">Your internet address can change. A name from Dynu always leads to this PC, and this PC keeps it up to date by itself.</p>
    ${field("awName", "Name", `You make it once at Dynu, for free. ${awLink("dynu_page", "Open dynu.com")}`, `value="${esc(s.name || "")}" placeholder="my-pc.example.net"`)}
    ${field("awPass", "Update password", "At Dynu: “IP Update Password”. Not the one of your account.", `type="password" ${s.name ? 'placeholder="Saved"' : ""}`)}
    <p class="awerr" id="awErr" role="alert"></p><p class="awsafe">Windows keeps the password safe on this PC. Dynu is asked only while Away is open.</p>`
    : `<p class="awwhy">When your provider gives you another address, you type the new one here.</p>
    ${field("awAddr", "Internet address", "The router shows it as “WAN IP” or “Internet IP”.", `value="${esc(s.address || "")}" placeholder="203.0.113.7"`)}
    <p class="awerr" id="awErr" role="alert"></p>`}
    <div class="acts"><button type="button" class="btn gray" data-aw="cancel" style="height:38px">Cancel</button><button type="button" class="btn blue" data-aw="save" style="height:38px">Save</button></div></div>`;
}
/* The help for the router: one rule, once. Nothing here knows a router or a provider. */
function awHelpDlg(s, other) {
  const copy = v => `<button type="button" class="dvlink awl" data-aw="copy" data-v="${esc(v)}">Copy</button>`;
  const row = (a, b, c = copy(b)) => `<div class="dvln"><span>${a}</span><b>${esc(b)}</b>${c}</div>`, port = String(+s.port);
  const svg = d => `<svg width="26" height="26" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${d}</svg>`;
  return `<div class="dlg awhelp scroll-y" role="dialog" aria-modal="true" aria-labelledby="awT"><h3 id="awT">One rule in your router</h3><p>You do this once. The rule says: whoever calls on this port goes to this PC.</p>
    <div class="awway"><span>${awGlobe(26)}<small>Outside</small></span><i>→</i><span>${svg('<rect x="3" y="13" width="18" height="7" rx="2"/><path d="M7 16.500h.01M11 16.500h.01M8 13V6M16 13V6"/>')}<small>Router</small></span><i>→</i><span>${svg('<rect x="3" y="4" width="18" height="12" rx="2"/><path d="M8 20h8M12 16v4"/>')}<small>This PC</small></span></div>
    <ol class="awsteps"><li><div><b>Open your router's page and sign in</b><small>The password is often on a sticker under the router.</small></div>${s.router ? `<button type="button" class="btn gray sm" data-aw="router_page">Open ${esc(s.router)}</button>` : ""}</li>
    <li><div><b>Look for “Port forwarding”</b><small>Some routers call it “Virtual server” or “NAT”.</small></div></li>
    <li><div><b>Add one rule with these values</b><div class="awvals">${row("Name", "Away")}${row("Protocol", "TCP", "<i></i>")}${row("Port outside", port)}${row("Port inside", port)}${row("Goes to (this PC)", s.home || "This PC is in no network", s.home ? copy(s.home) : "<i></i>")}</div>
    <small>Always give this PC the same address in the router, then the rule stays right.</small>${s.open ? "" : other ? `<div class="awport"><input id="awPort" class="awin" inputmode="numeric" maxlength="5" value="${port}" aria-label="Another port"><button type="button" class="btn gray sm" data-aw="port_save">Use this port</button></div>` : awLink("port", "Use another port")}</div></li>
    <li><div>${s.name ? `<b>Save it</b><small>From outside this PC is found as ${esc(s.name)}. ${awLink("name", "Change")}</small>` : `<b>Save it, then type your internet address here</b><small>The router shows it as “WAN IP” or “Internet IP”. ${awLink("name", "Use a name")}</small><input id="awAddr" class="awin" autocomplete="off" spellcheck="false" value="${esc(s.address || "")}" placeholder="203.0.113.7" aria-label="Your internet address">`}</div></li>
    <li><div><b>Try it</b><small>Open Away. Turn off Wi-Fi on your phone and tap this PC.</small></div></li></ol>
    <p class="awerr" id="awErr" role="alert"></p><div class="acts"><button type="button" class="btn blue" data-aw="done" style="height:38px">Done</button></div></div>`;
}
function awPut(box, html) {
  if (box.awHtml === html) return; box.awHtml = html;
  const f = box.contains(document.activeElement) && document.activeElement.dataset.aw, h = f && document.activeElement.dataset.h;
  box.innerHTML = html; if (f) box.querySelector(`[data-aw="${f}"]${h ? `[data-h="${h}"]` : ""}`)?.focus();
}
function awDraw() { const s = awState(); awPut(awTop, awCard(s, DV.devs)); awPut(awHome, awHomeCard(s, DV.devs)); awQuestion(s.ask); }
/* A phone asks to be let in from outside. The question stands over everything until somebody answers it or the phone stops asking. */
function awQuestion(ask) {
  const id = ask ? ask.pairing_id + " " + ask.number : ""; if (id === AW.ask) return;
  AW.ask = id; clearTimeout(AW.askHide);
  if (!ask) { awAsk.classList.remove("on"); AW.askHide = setTimeout(() => { awAsk.hidden = true; awAsk.replaceChildren(); }, 220); return; }
  const d = DV.devs.find(d => d.pairing_id === ask.pairing_id) || ask, twin = DV.devs.filter(x => dvName(x).toLowerCase() === dvName(ask).toLowerCase()).length > 1;
  awAsk.innerHTML = `<div class="dlg awask" role="dialog" aria-modal="true" aria-labelledby="awQ" tabindex="-1"><span class="dvpic big">${phoneSvg(d.shape, 58)}</span><h3 id="awQ">Let ${esc(dvName(ask))}${twin ? ` (ID ${esc(ask.short_id)})` : ""} in from outside?</h3><p>It can then open this PC's shared folder from anywhere, while Away is open.</p><div class="acts"><button type="button" class="btn gray" data-ask="no" style="height:38px">Don't allow</button><button type="button" class="btn blue" data-ask="yes" style="height:38px">Allow</button></div></div>`;
  AW.asked = Date.now(); awAsk.hidden = false; requestAnimationFrame(() => awAsk.classList.add("on")); (awAsk.querySelector(".dlg") || awAsk).focus();
}
async function awAnswer(yes) {
  const [pairing_id, number] = AW.ask.split(" ");
  // It comes up by itself. So a click that was meant for something under it doesn't count.
  if (!number || Date.now() - AW.asked < 600) return;
  if (!(await awDo({ action: "answer", pairing_id, number, yes }))) pollStatus();
  trustLoad();
}
function awShow(kind, from) {
  const s = awState(); if (!s.built) return;
  if (from) AW.from = from;
  const typed = kind === "help" && AW.dlg === "help" ? $("#awAddr", awScrim)?.value : "";
  AW.dlg = kind; clearTimeout(AW.hide); awScrim.innerHTML = kind === "name" ? awNameDlg(s, AW.by) : awHelpDlg(s, AW.port);
  if (typed) $("#awAddr", awScrim).value = typed;
  awScrim.hidden = false; requestAnimationFrame(() => awScrim.classList.add("on")); (awScrim.querySelector(AW.port ? "#awPort" : kind === "name" ? "input" : '[data-aw="done"]') || awScrim).focus();
}
/* The window for the address goes back to the help when it was opened there. */
function awHide() {
  if (AW.dlg === "name" && AW.back) { AW.back = false; awShow("help"); return; }
  AW.dlg = ""; AW.port = false; awScrim.classList.remove("on"); AW.hide = setTimeout(() => { awScrim.hidden = true; awScrim.replaceChildren(); }, 220);
  AW.from?.isConnected && AW.from.focus(); AW.from = null;
}
function awSay(words) { const n = $("#awErr", awScrim); if (n) n.textContent = words; }
/* One step in the engine. Its answer is how Away stands then, so what is shown is what is. */
async function awDo(json) {
  if (AW.busy) return false; AW.busy = true;
  try { const s = await api("/_nx_ui/away", { method: "POST", json }); if (s && s.built && ST) ST.away = s; awDraw(); dvDraw(); return true; }
  catch (e) { if (AW.dlg) awSay(e.status === 409 ? e.message : why(e)); else fail(e); return false; }
  finally { AW.busy = false; }
}
async function awClick(e) {
  const b = e.target.closest("[data-aw]"); if (!b) return;
  const act = b.dataset.aw, val = id => ($("#" + id, awScrim)?.value || "").trim();
  if (act === "hours") { AW.hours = +b.dataset.h || "always"; awDraw(); return; }
  if (act === "devices") { go("devices"); return; }
  if (act === "open") { b.disabled = true; if (!(await awDo({ action: "open", hours: AW.hours }))) { b.disabled = false; pollStatus(); } return; }
  if (act === "close") { b.disabled = true; if (!(await awDo({ action: "close" }))) { b.disabled = false; pollStatus(); } return; }
  if (act === "help") { awShow("help", b); return; }
  if (act === "name") { AW.port = false; AW.back = AW.dlg === "help"; AW.by = !AW.back && awState().address && !awState().name ? "address" : "name"; awShow("name", AW.back ? null : b); return; }
  if (act === "by") { if (AW.by !== b.dataset.by) { AW.by = b.dataset.by; awShow("name"); } return; }
  if (act === "cancel") { awHide(); return; }
  if (act === "router_page" || act === "dynu_page") { e.preventDefault(); try { await api("/_nx_ui/away", { method: "POST", json: { action: act } }); } catch (err) { awSay(why(err)); } return; }
  if (act === "copy") { try { await navigator.clipboard.writeText(b.dataset.v); b.textContent = "Copied"; sfx("copy"); setTimeout(() => { b.textContent = "Copy"; }, 1500); } catch (err) { awSay("Windows didn't let the text be copied."); } return; }
  if (act === "port") { AW.port = true; awShow("help"); return; }
  if (act === "port_save") { if (await awDo({ action: "port", port: +val("awPort") || 0 })) { AW.port = false; awShow("help"); } return; }
  if (act === "save") {
    const ok = AW.by === "name" ? await awDo({ action: "name", name: val("awName"), password: $("#awPass", awScrim).value }) : await awDo({ action: "address", address: val("awAddr") });
    if (ok) awHide(); return;
  }
  if (act === "done") {
    const typed = val("awAddr"); if (typed && typed !== awState().address && !(await awDo({ action: "address", address: typed }))) return;
    if (await awDo({ action: "rule_made" })) awHide();
  }
}
for (const box of [awTop, awHome, awScrim]) box.addEventListener("click", awClick);
awAsk.addEventListener("click", e => { const b = e.target.closest("[data-ask]"); return b && awAnswer(b.dataset.ask === "yes"); });
awAsk.addEventListener("keydown", e => { if (e.key === "Escape") { e.stopPropagation(); awAnswer(false); } });
awScrim.addEventListener("input", e => { if (e.target.id === "awAddr") awSay(awShared(e.target.value) ? AW_SHARED : ""); });
awScrim.addEventListener("keydown", e => {
  if (e.key === "Escape") { e.stopPropagation(); awHide(); }
  if (e.key === "Enter" && e.target.tagName === "INPUT") { e.preventDefault(); awScrim.querySelector(e.target.id === "awPort" ? '[data-aw="port_save"]' : AW.dlg === "name" ? '[data-aw="save"]' : '[data-aw="done"]').click(); }
});

onShow.settings = () => { if ($("#paneConn", sp).classList.contains("cur")) connInfo(); if ($("#paneAbout", sp).classList.contains("cur")) { repLoad(); } };

// Build 60: Connections first, then Appearance, Sounds and About.
const SEG = { conn: "#paneConn", appear: "#paneAppear", sounds: "#paneSounds", about: "#paneAbout" };
function settingsTab(which, quiet) {
  $("#segConn", sp).checked = which === "conn"; $("#segAppear", sp).checked = which === "appear";
  $("#segSounds", sp).checked = which === "sounds"; $("#segAbout", sp).checked = which === "about";
  for (const k in SEG) $(SEG[k], sp).classList.toggle("cur", k === which);
  if (which === "conn" || which === "about") connInfo();
  if (which === "about") logInfo();
  if (which === "about") { repLoad(); }
  if (!quiet) sfx("tabSwitch");
}
$("#segSounds", sp).addEventListener("change", () => settingsTab("sounds"));
$("#segAppear", sp).addEventListener("change", () => settingsTab("appear"));
$("#segConn", sp).addEventListener("change", () => settingsTab("conn"));
$("#segAbout", sp).addEventListener("change", () => settingsTab("about"));
// Build 67: where companion.log is, and a button that opens its folder with the file selected.
$("#abExport", sp).addEventListener("click", async () => {
  // Build 75 (NX075-11): one export at a time, and the answer says whether any records were saved.
  const btn = $("#abExport", sp);
  if (btn.disabled) return;
  btn.disabled = true;
  try {
    // Build 80 (NX080-08): saved is saved; File Explorer not showing the file is no failure.
    const r = await api("/_nx_ui/pc/export-logs",{method:"POST"});
    const saved = r && r.records === 0 ? "Diagnostics saved. There are no records yet, so the file is empty." : "Diagnostics saved.";
    if (r && r.shown === false) await confirmDlg(saved, "Saved as NewExplorer-Diagnostics.jsonl in the log folder.\n" + (r.path || ""), "OK", null);
    else toast("ok", saved);
  }
  catch(e) { fail(e,"Could not export diagnostics"); }
  finally { btn.disabled = false; }
});
$("#abLogs", sp).addEventListener("click", async () => {
  try { await api("/_nx_ui/pc/open-logs", { method: "POST" }); }
  catch (e) { fail(e, "Couldn't open the log folder"); }
});
const tEl = id => $("#" + id, sp);
/* Build 80 (NX080-05): Send report writes a report into a folder chosen here once, usually one that Google Drive
   syncs. Only this window can choose it. The engine answers with numbers and fixed words, never the path. */
const REP_RESULT = { saved: "saved", pc_only: "saved with the PC's part only", no_folder: "no folder was chosen",
  folder_missing: "the folder wasn't there", name_taken: "another file has its name", write_failed: "it couldn't be written" };
const REP_ERROR = { no_folder: "Choose a report folder first.", folder_missing: "The report folder isn't there. Is Google Drive running?",
  not_writable: "That folder doesn't take new files. Choose another one.",
  name_taken: "There is already a file named LATEST-REPORT.md in that folder that NewExplorer didn't make. Rename it or choose another folder.", write_failed: "The report couldn't be written in that folder.",
  too_soon: "A report was sent a moment ago. Try again in a few seconds." };
function repShow(r) {
  tEl("tRepPath").textContent = r && r.folder ? r.folder + (r.present ? "" : " (not there now)") : "Not chosen yet";
  const l = r && r.last;
  tEl("tRepLast").textContent = l ? `Last report: ${new Date(l.utc_ms).toLocaleString()}, from the ${l.from === "iphone" ? "iPhone" : "PC"}, ${REP_RESULT[l.result] || l.result}.` : "No report sent yet.";
}
async function repLoad() { try { repShow(await api("/_nx_ui/report")); } catch (e) {} }
const repFail = (e, what) => fail(e, what, REP_ERROR[e && e.message]);
async function repPick() {
  if (!(TAURI && TAURI.dialog)) { toast("warn", "Choose the report folder in the NewExplorer Companion window."); return false; }
  const dir = await pickFolder("Choose the report folder"); if (!dir) return false;
  try { repShow(await api("/_nx_ui/report/folder", { method: "POST", json: { path: dir } })); return true; }
  catch (e) { repFail(e, "Couldn't use that folder"); return false; }
}
tEl("tRepPick").addEventListener("click", repPick);
tEl("tRepSend").addEventListener("click", async () => {
  const btn = tEl("tRepSend"); if (btn.disabled) return;
  btn.disabled = true;
  try {
    let st = null; try { st = await api("/_nx_ui/report"); } catch (e) {}
    // Without a folder, Send report opens Choose… first.
    if (!st || !st.folder) { if (!await repPick()) return; }
    const r = await api("/_nx_ui/report/send", { method: "POST" });
    toast("ok", "Saved in the report folder on this PC" + (r && r.pc_only ? ", with the PC's part only." : "."));
  }
  catch (e) { repFail(e, "Couldn't send the report"); }
  finally { btn.disabled = false; repLoad(); }
});

function logInfo() { api("/_nx_ui/pc/log-path").then(r => { if (r && r.path) $("#abLog", sp).textContent = r.path; }).catch(() => {}); }
$("#abOpen", sp).addEventListener("click", async () => {
  try { await api("/_nx_ui/open-repo", { method: "POST" }); }
  catch (e) { fail(e, "Couldn't open the project page"); }
});


/* ================= START ================= */
function resetPhone() {
  clearListingRetry();
  if (vItem || vFiles) { closeViewer(); vBody.replaceChildren(); dropBlob(); viewer.hidden = true; }
  stopPhotoLoads(); PH.loading = PH.more = false; phLast = -1;
  // A fresh connection may be a different iPhone or a changed library: start Photos and Files over.
  if (PH.ctrl) PH.ctrl.abort(); PH.albums = []; PH.items = []; PH.sel.clear(); PH.seq++; phGrid.innerHTML = ""; phSelUI();
  FI.epoch++; fiInvalidate(); FI.roots = []; FI.hist = []; FI.root = ""; FI.path = "/";
}
function phoneReady() {
  resetPhone();
  if (cur === "photos") startPhotos(); else if (cur === "files") startFiles();
}
const _lockPanels = lockPanels;
lockPanels = function () { _lockPanels(); phSelUI(); fiSelUI(); };
let statusT = 0;
async function statusLoop() {
  clearTimeout(statusT);
  try { await pollStatus(); }
  finally { clearTimeout(statusT); statusT = setTimeout(statusLoop, document.hidden ? 5000 : 1500); }
}
document.addEventListener("visibilitychange", () => {
  ++statusSeq;
  if (document.hidden) { resumeRead = true; resetPhone(); return; }
  resumeRead = true; statusLoop(); pollSoon();
});
(async () => {
  try { const u = await api("/_nx_ui/ui-settings"); if (u && typeof u === "object") UIS = u; } catch (e) {}
  S = loadSound(UIS.sound); A = { ...DEF_A, ...(UIS.appear || {}) };
  applyA(); renderSounds(); appearUI(); settingsTab("conn", true); placeNav(false);
  lockPanels();
  await statusLoop();
  pollTransfers();
  await startPc(); pinsLook();
  const want = asked || location.hash.slice(1); if (pages[want]) go(want, true);
  started = true;
  askLeftovers();
  // CI only (Scripts/windows_screenshots.ps1): open one file in the viewer at start, to take its picture.
  if (typeof UIS.openOnStart === "string" && UIS.openOnStart) {
    const path = UIS.openOnStart, it = { name: path.split(/[\\/]/).pop(), path, dir: false, size: 0 };
    // Build 68: the screenshot test can also ask for a section cut on the model (openCut: axis, t, part, az, el).
    if (UIS.openCut && typeof UIS.openCut === "object") PV.testCut = UIS.openCut;
    // Build 69: and a layer, sheet, Layers list, ruler or 3D for G-code and DXF (openPlan).
    if (UIS.openPlan && typeof UIS.openPlan === "object") PV.testPlan = UIS.openPlan;
    // Build 70: the Print panel of a 3MF (openPrint: plate, bed) and a drag on the axis globe (openGlobe: dx, dy).
    if (UIS.openPrint && typeof UIS.openPrint === "object") PV.testPrint = UIS.openPrint;
    if (UIS.openGlobe && typeof UIS.openGlobe === "object") PV.testGlobe = UIS.openGlobe;
    delete UIS.openOnStart; delete UIS.openCut; delete UIS.openPlan; delete UIS.openPrint; delete UIS.openGlobe; persist(); openPcViewer({ view: [it] }, it);
  }
})();
// Build 79 (NX079-06): a Save to PC that was cut off by a shutdown leaves its unfinished copy hidden in the shared
// folder. The engine knows which file it was; it is removed only when you say so.
async function askLeftovers() {
  try {
    const files = (await api("/_nx_ui/leftovers")).files || []; if (!files.length) return;
    const size = fmtSize(files.reduce((n, f) => n + (+f.size || 0), 0));
    if (!await confirmDlg(files.length === 1 ? "An unfinished copy was left behind" : `${files.length} unfinished copies were left behind`,
      `A Save to PC didn't finish before the Companion closed. What it had copied takes ${size} in the shared folder and can't be used.\n\nRemove it?`, "Remove", "Not now")) return;
    const r = await api("/_nx_ui/leftovers", { method: "POST", json: { action: "remove", ids: files.map(f => f.id) } });
    toast(r.left ? "warn" : "ok", r.left ? "Some of it is in use and couldn't be removed." : `Removed ${size}.`);
  } catch (e) {}
}
// The window calls this when it is started again with --page. A page asked for while the window is
// still starting is opened when it's ready, so the start doesn't switch back to its own page.
let started = false, asked = "";
window.nxGo = name => { if (!pages[name]) return; if (started) go(name); else asked = name; };

/* ===== Build 62: archives open like folders, the viewer, ISO files, compare folders and duplicates ===== */
const ARC_SEP = "::";
const isArc = path => typeof path === "string" && path.includes(ARC_SEP);
function arcParts(path) { const i = path.indexOf(ARC_SEP); return { file: path.slice(0, i), inner: path.slice(i + ARC_SEP.length) }; }
const ARC_RE = /\.(zip|7z|rar|tar|tgz|tar\.gz|iso)$/i;
const isArchiveFile = it => !!it && !it.dir && !it.arc && ARC_RE.test(it.name);
const isIso = it => !!it && !it.dir && !it.arc && ext(it.name) === "iso";
const realPath = p => !!(p && p.path && !p.loading && !p.closing) && !isArc(p.path);
function parentOf(path) {
  const s = sepOf(path), t = String(path).replace(/[\\/]+$/, ""), i = t.lastIndexOf(s);
  if (i < 0) return "";
  return i <= 2 && /^[A-Za-z]:/.test(t) ? t.slice(0, i + 1) : t.slice(0, i);
}
// What each archive holds, read once and kept until you refresh.
const ARC = new Map();
const arcItem = (file, e) => ({ name: e.name, path: file + ARC_SEP + e.inner, inner: e.inner, dir: e.dir, size: e.size, mtime: e.mtime, arc: file, enc: e.enc });
function arcItemsAt(r, file, inner) {
  const pre = inner ? inner + "/" : "";
  return r.items.filter(e => e.inner.length > pre.length && e.inner.startsWith(pre) && !e.inner.slice(pre.length).includes("/")).map(e => arcItem(file, e));
}
async function arcList(file) {
  if (ARC.has(file)) return ARC.get(file);
  for (;;) {
    try { const r = await api(`/_nx_ui/pc/archive/list?path=${q(file)}`); ARC.set(file, r); return r; }
    catch (e) { if (e.status !== 401) throw e; if (!(await unlockArc(file))) return null; }
  }
}
/* the password box: the password goes to the engine, which keeps it until it closes */
const pwEl = $("#pw"), pwIn = $("#pwIn");
function askPassword(text) {
  return new Promise(res => {
    $("#pwP").textContent = text; pwIn.value = ""; pwEl.hidden = false; requestAnimationFrame(() => pwEl.classList.add("on")); setTimeout(() => pwIn.focus(), 30);
    const done = v => { pwEl.classList.remove("on"); setTimeout(() => pwEl.hidden = true, 220); $("#pwYes").onclick = $("#pwNo").onclick = pwIn.onkeydown = null; res(v); };
    $("#pwYes").onclick = () => done(pwIn.value); $("#pwNo").onclick = () => done(null);
    pwIn.onkeydown = e => { e.stopPropagation(); if (e.key === "Enter" && pwIn.value) done(pwIn.value); if (e.key === "Escape") done(null); };
  });
}
async function unlockArc(file) {
  let note = `“${baseName(file)}” is protected. Type its password to open it.`;
  for (;;) {
    const pw = await askPassword(note); if (pw === null) return false;
    if (!pw) continue;
    try { await api("/_nx_ui/pc/archive/unlock", { method: "POST", json: { path: file, password: pw } }); ARC.delete(file); return true; }
    catch (e) { if (e.status === 401) { note = "That password didn't work. Try again."; sfx("error"); continue; } fail(e); return false; }
  }
}
// One item copied out of its archive, for the viewer or for Windows to open.
async function arcFile(it) {
  const call = () => api(`/_nx_ui/pc/archive/view?path=${q(it.arc)}&name=${q(it.inner)}`);
  try { return (await call()).file; } catch (e) { if (e.status !== 401) throw e; }
  if (!(await unlockArc(it.arc))) return null;
  return (await call()).file;
}
async function openWithWindows(it) {
  try { const path = it.arc ? await arcFile(it) : it.path; if (path) await api("/_nx_ui/pc/open", { method: "POST", json: { path } }); }
  catch (e) { fail(e, "Couldn't open it"); }
}
// Extract all of an archive (names empty) or the chosen items. No dest: a new folder next to the archive.
async function extractArc(file, opt, refreshDir) {
  const body = { path: file, names: opt.names || [], base: opt.base || "", dest: opt.dest || "" };
  for (let tries = 0; tries < 2; tries++) {
    try {
      const r = await api("/_nx_ui/pc/archive/extract", { method: "POST", json: body });
      pendingOp = r.id; pollSoon();
      onJobEnd(r.id).then(t => { refreshPath(refreshDir); if (t && t.state === "failed" && /password/i.test(t.error || "")) ARC.delete(file); });
      return;
    } catch (e) {
      if (e.status === 401 && tries === 0 && (await unlockArc(file))) continue;
      if (e.status !== 401) fail(e, "Couldn't extract");
      return;
    }
  }
}
function extractSelected(p, items, dest) {
  const { file, inner } = arcParts(p.path);
  extractArc(file, { names: items.map(i => i.inner), base: inner, dest }, dest || parentOf(file));
}

/* ISO files (build 67): they open inside the app like a ZIP. A UDF disc the engine can't read itself is
   mounted by Windows with no drive letter; the window ejects it when no pane shows it any more. */
function isoOf(p) {
  if (!p || !isArc(p.path)) return null;
  const f = arcParts(p.path).file, r = ARC.get(f);
  return r && r.mounted ? f : null;
}
async function ejectIso(p, quiet) {
  const iso = typeof p === "string" ? p : isoOf(p); if (!iso) return;
  try {
    await api("/_nx_ui/pc/iso/eject", { method: "POST", json: { path: iso } });
    ARC.delete(iso);
    P.filter(x => isArc(x.path) && arcParts(x.path).file === iso).forEach(x => nav(x, parentOf(iso), -1, true));
    if (!quiet) toast("ok", `Ejected “${baseName(iso)}”`);
  } catch (e) { if (!quiet) fail(e); }
}
// Called after a pane leaves a folder: a mounted ISO that no pane shows any more is ejected.
function ejectUnused(oldPath) {
  if (!isArc(oldPath)) return;
  const f = arcParts(oldPath).file, r = ARC.get(f);
  if (!r || !r.mounted || P.some(x => isArc(x.path) && arcParts(x.path).file === f)) return;
  ejectIso(f, true);
}

/* the viewer: pictures with zoom, video, sound, PDF, Markdown, and text or code with Find */
const IMG_V = new Set(["jpg", "jpeg", "jfif", "png", "gif", "webp", "bmp", "ico", "avif", "svg"]);
const VID_V = new Set(["mp4", "m4v", "mov", "webm", "mkv", "ogv"]);
const AUD_V = new Set(["mp3", "m4a", "aac", "wav", "ogg", "oga", "opus", "flac"]);
const TXT_V = new Set(["txt", "log", "json", "jsonc", "xml", "html", "htm", "css", "scss", "less", "js", "mjs", "cjs", "ts", "tsx", "jsx", "py", "rs", "c", "h", "cpp", "hpp", "cc", "cxx", "cs", "java", "kt", "kts", "swift", "go", "rb", "php", "sh", "bash", "zsh", "bat", "cmd", "ps1", "psm1", "ini", "cfg", "conf", "toml", "yaml", "yml", "csv", "tsv", "sql", "lua", "r", "pl", "dart", "vue", "svelte", "gradle", "properties", "env", "gitignore", "gitattributes", "editorconfig", "srt", "vtt", "nfo", "reg", "inf", "iss", "plist", "m", "mm", "asm", "s", "make", "cmake", "dockerfile", "tex", "rst", "adoc"]);
const M3D_V = new Set(["stl", "obj", "3mf", "step", "stp", "iges", "igs", "scad"]);
const GC_V = new Set(["gcode", "gco", "g", "nc", "cnc", "tap", "mpf"]);
const TXT_NAMES = new Set(["makefile", "dockerfile", "license", "readme", "changelog", "authors", "copying"]);
function viewKind(name) {
  const e = ext(name);
  if (IMG_V.has(e)) return "img"; if (VID_V.has(e)) return "video"; if (AUD_V.has(e)) return "audio";
  // Build 69: G-code (and a sliced .gcode.3mf, which holds G-code for each plate) and DXF drawings.
  if (/\.gcode\.3mf$/i.test(String(name)) || GC_V.has(e)) return "gcode"; if (e === "dxf") return "dxf";
  if (e === "pdf") return "pdf"; if (e === "md" || e === "markdown") return "md"; if (M3D_V.has(e)) return "3d";
  if (TXT_V.has(e) || (!e && TXT_NAMES.has(String(name).toLowerCase()))) return "text";
  return null;
}
const pcv = $("#pcv"), pvBody = $("#pvBody"), pvName = $("#pvName"), pvPos = $("#pvPos"), pvZoom = $("#pvZoom"), pvFind = $("#pvFind"), pvQ = $("#pvQ"), pvHits = $("#pvHits");
const PV = { list: [], i: 0, seq: 0, z: null, find: null };
const fileUrl = path => `/_nx_ui/pc/file?path=${q(path)}`;
function openPcViewer(p, it) {
  PV.pane = p; PV.list = p.view.filter(x => !x.dir && viewKind(x.name)); PV.i = Math.max(0, PV.list.indexOf(it));
  if (!PV.list.length) { PV.list = [it]; PV.i = 0; }
  pcv.hidden = false; requestAnimationFrame(() => pcv.classList.add("on")); $("#pvClose").focus(); sfx("pane");
  showPv();
}
function closePcViewer() {
  pcv.classList.remove("on"); PV.seq++; $$("video,audio", pvBody).forEach(m => m.pause()); stop3d();
  setTimeout(() => { pcv.hidden = true; pvBody.innerHTML = ""; }, 200);
}
async function showPv() {
  const it = PV.list[PV.i], my = ++PV.seq, kind = viewKind(it.name);
  pvName.textContent = it.name; pvPos.textContent = PV.list.length > 1 ? `${PV.i + 1} of ${PV.list.length}` : "";
  $("#pvPrev").disabled = $("#pvNext").disabled = PV.list.length < 2;
  pvZoom.hidden = kind !== "img"; pvFind.hidden = kind !== "text"; PV.z = null; PV.find = null; pvQ.value = ""; pvHits.textContent = "";
  $$("video,audio", pvBody).forEach(m => m.pause()); stop3d();
  pvBody.className = "vbody"; pvBody.innerHTML = '<div class="empty">Loading…</div>';
  let path = it.path;
  try { if (it.arc) path = await arcFile(it); } catch (e) { if (my === PV.seq) pvMsg(why(e)); return; }
  if (my !== PV.seq) return;
  if (!path) { pvMsg("This item is protected. Open it again and type the password."); return; }
  const url = fileUrl(path);
  if (kind === "img") showImg(url, my);
  else if (kind === "video") { pvBody.innerHTML = `<video controls autoplay src="${esc(url)}"></video>`; mediaFail(); }
  else if (kind === "audio") { pvBody.innerHTML = `<div class="pvaudio"><div class="pvnote">♪</div><b>${esc(it.name)}</b><audio controls autoplay src="${esc(url)}"></audio></div>`; mediaFail(); }
  else if (kind === "3d") show3d(path, it, my);
  else if (kind === "gcode") showGcode(path, it, my);
  else if (kind === "dxf") showDxf(path, it, my);
  else if (kind === "pdf") { pvBody.classList.add("pvpdf"); pvBody.innerHTML = `<iframe title="${esc(it.name)}" src="${esc(url)}"></iframe>`; }
  else showText(url, kind, my, it.size);
}
function pvMsg(text) { pvBody.className = "vbody"; const d = document.createElement("div"); d.className = "empty"; d.textContent = text; pvBody.innerHTML = ""; pvBody.appendChild(d); }
function mediaFail() { const m = $("video,audio", pvBody); if (m) m.addEventListener("error", () => pvMsg("Windows can't play this file in the window. Use Open with Windows."), { once: true }); }
function pvStep(d) { if (PV.list.length < 2) return; PV.i = (PV.i + d + PV.list.length) % PV.list.length; showPv(); sfx("sel"); }

/* pictures: wheel or + and − to zoom (around the pointer), drag to move, double-click for Fit or 100% */
function showImg(url, my) {
  const img = new Image(); img.alt = ""; img.draggable = false;
  img.onerror = () => { if (my === PV.seq) pvMsg("This picture can't be shown here. Use Open with Windows."); };
  img.onload = () => {
    if (my !== PV.seq) return;
    pvBody.className = "vbody pvstage"; pvBody.innerHTML = ""; pvBody.appendChild(img);
    PV.z = { img, w: img.naturalWidth || 1, h: img.naturalHeight || 1, s: 1, x: 0, y: 0 }; zFit();
  };
  img.src = url;
}
function zFitScale() { const z = PV.z, r = pvBody.getBoundingClientRect(); return Math.min(1, (r.width - 48) / z.w, (r.height - 24) / z.h) || 1; }
function zApply() { const z = PV.z; if (!z) return; z.img.style.width = z.w + "px"; z.img.style.height = z.h + "px"; z.img.style.transform = `translate(${z.x}px, ${z.y}px) scale(${z.s})`; $("#pvPct").textContent = Math.round(z.s * 100) + "%"; }
function zFit() { const z = PV.z; if (!z) return; z.s = zFitScale(); z.x = z.y = 0; zApply(); }
function zTo(s, cx, cy) {
  const z = PV.z; if (!z) return; const r = pvBody.getBoundingClientRect();
  s = Math.max(0.05, Math.min(16, s));
  // Keep the point under the pointer still: positions are from the stage's centre.
  const px = (cx === undefined ? r.width / 2 : cx - r.left) - r.width / 2, py = (cy === undefined ? r.height / 2 : cy - r.top) - r.height / 2;
  z.x = px - (px - z.x) * s / z.s; z.y = py - (py - z.y) * s / z.s; z.s = s; zApply();
}
pvBody.addEventListener("wheel", e => { if (!PV.z) return; e.preventDefault(); zTo(PV.z.s * (e.deltaY < 0 ? 1.15 : 1 / 1.15), e.clientX, e.clientY); }, { passive: false });
pvBody.addEventListener("dblclick", e => { if (!PV.z) return; const fit = zFitScale(); if (Math.abs(PV.z.s - fit) < 0.01) zTo(1, e.clientX, e.clientY); else zFit(); });
pvBody.addEventListener("pointerdown", e => {
  if (!PV.z || e.button !== 0) return; const z = PV.z, sx = e.clientX - z.x, sy = e.clientY - z.y;
  pvBody.setPointerCapture(e.pointerId); pvBody.classList.add("grabbing");
  const mv = ev => { z.x = ev.clientX - sx; z.y = ev.clientY - sy; zApply(); };
  const up = () => { pvBody.classList.remove("grabbing"); pvBody.removeEventListener("pointermove", mv); pvBody.removeEventListener("pointerup", up); pvBody.removeEventListener("pointercancel", up); };
  pvBody.addEventListener("pointermove", mv); pvBody.addEventListener("pointerup", up); pvBody.addEventListener("pointercancel", up);
});
pvZoom.addEventListener("click", e => { const z = e.target.closest("[data-z]")?.dataset.z; if (!z || !PV.z) return; if (z === "fit") zFit(); else zTo(PV.z.s * (z === "in" ? 1.25 : 0.8)); });
window.addEventListener("resize", () => { if (PV.z && !pcv.hidden) zFit(); });

/* text and code: the first 2 MB, with Find; Markdown is shown formatted */
const TEXT_MAX = 2 * 1024 * 1024;
function decodeText(buf) {
  const b = new Uint8Array(buf);
  if (b[0] === 0xFF && b[1] === 0xFE) return new TextDecoder("utf-16le").decode(b.subarray(2));
  if (b[0] === 0xFE && b[1] === 0xFF) return new TextDecoder("utf-16be").decode(b.subarray(2));
  if (b[0] === 0xEF && b[1] === 0xBB && b[2] === 0xBF) return new TextDecoder("utf-8").decode(b.subarray(3));
  try { return new TextDecoder("utf-8", { fatal: true }).decode(b); } catch (e) { return new TextDecoder("windows-1252").decode(b); }
}
async function showText(url, kind, my, size) {
  let text;
  try {
    const r = await api(url, { raw: true, headers: { Range: `bytes=0-${TEXT_MAX - 1}` } });
    text = decodeText(await r.arrayBuffer());
  } catch (e) { if (my === PV.seq) pvMsg(why(e)); return; }
  if (my !== PV.seq) return;
  const cut = size > TEXT_MAX ? `<div class="pvcut">Showing the first 2 MB of ${esc(fmtSize(size))}. Use Open with Windows for the rest.</div>` : "";
  if (kind === "md") { pvBody.className = "vbody pvdoc scroll-y"; pvBody.innerHTML = cut + `<article class="md">${mdHTML(text)}</article>`; return; }
  pvBody.className = "vbody pvdoc scroll-y"; pvBody.innerHTML = cut + `<pre class="pvtext"></pre>`;
  PV.find = { text, pre: $(".pvtext", pvBody), marks: [], at: -1 }; PV.find.pre.textContent = text;
}
function runFind(step) {
  const f = PV.find; if (!f) return; const qy = pvQ.value;
  if (step === undefined) {
    if (!qy) { f.pre.textContent = f.text; f.marks = []; pvHits.textContent = ""; return; }
    const low = f.text.toLowerCase(), ql = qy.toLowerCase(); let h = "", i = 0, n = 0;
    for (let j = low.indexOf(ql); j >= 0 && n < 5000; j = low.indexOf(ql, j + ql.length)) { h += esc(f.text.slice(i, j)) + `<mark>${esc(f.text.slice(j, j + ql.length))}</mark>`; i = j + ql.length; n++; }
    f.pre.innerHTML = h + esc(f.text.slice(i)); f.marks = $$("mark", f.pre); f.at = f.marks.length ? 0 : -1;
  } else if (f.marks.length) f.at = (f.at + step + f.marks.length) % f.marks.length;
  f.marks.forEach((m, k) => m.classList.toggle("cur", k === f.at));
  if (f.at >= 0) f.marks[f.at].scrollIntoView({ block: "center" });
  pvHits.textContent = qy ? (f.marks.length ? `${f.at + 1} of ${f.marks.length}${f.marks.length >= 5000 ? "+" : ""}` : "No matches") : "";
}
let findT = 0;
pvQ.addEventListener("input", () => { clearTimeout(findT); findT = setTimeout(() => runFind(), 160); });
pvQ.addEventListener("keydown", e => { e.stopPropagation(); if (e.key === "Enter") { e.preventDefault(); runFind(e.shiftKey ? -1 : 1); } if (e.key === "Escape") { pvQ.value = ""; runFind(); pvQ.blur(); } });
pvFind.addEventListener("click", e => { const d = e.target.closest("[data-f]")?.dataset.f; if (d) { e.preventDefault(); runFind(+d); } });
// Markdown: everything is escaped first, so a file can only add the formatting below. Links show
// their address and don't open, so a file can't send the window anywhere.
function mdInline(s) {
  return s
    .replace(/`([^`]+)`/g, (m, c) => `<code>${c}</code>`)
    .replace(/!\[([^\]]*)\]\(([^)\s]+)[^)]*\)/g, (m, a) => `<span class="mdimg">[${a || "picture"}]</span>`)
    .replace(/\[([^\]]+)\]\(([^)\s]+)[^)]*\)/g, (m, t, u) => `<span class="mdl" title="${u}">${t}</span>`)
    .replace(/\*\*([^*]+)\*\*/g, "<b>$1</b>").replace(/__([^_]+)__/g, "<b>$1</b>")
    .replace(/(^|[^*])\*([^*\s][^*]*)\*/g, "$1<i>$2</i>").replace(/(^|\W)_([^_\s][^_]*)_(?=\W|$)/g, "$1<i>$2</i>")
    .replace(/~~([^~]+)~~/g, "<s>$1</s>");
}
function mdHTML(src) {
  const L = esc(src).replace(/\r\n?/g, "\n").split("\n"); let h = "", para = [], list = null, i = 0;
  const flushP = () => { if (para.length) { h += `<p>${mdInline(para.join(" "))}</p>`; para = []; } };
  const flushL = () => { if (list) { h += `<${list.t}>${list.items.map(x => `<li>${mdInline(x)}</li>`).join("")}</${list.t}>`; list = null; } };
  const cells = r => r.replace(/^\s*\|/, "").replace(/\|\s*$/, "").split("|").map(c => mdInline(c.trim()));
  while (i < L.length) {
    const ln = L[i];
    if (/^\s*```/.test(ln)) { flushP(); flushL(); const code = []; i++; while (i < L.length && !/^\s*```/.test(L[i])) code.push(L[i++]); i++; h += `<pre><code>${code.join("\n")}</code></pre>`; continue; }
    let m;
    if ((m = ln.match(/^(#{1,6})\s+(.*)$/))) { flushP(); flushL(); h += `<h${m[1].length}>${mdInline(m[2].replace(/\s#+\s*$/, ""))}</h${m[1].length}>`; i++; continue; }
    if (/^\s*([-*_])(\s*\1){2,}\s*$/.test(ln)) { flushP(); flushL(); h += "<hr>"; i++; continue; }
    if (/^\s*\|.*\|\s*$/.test(ln) && i + 1 < L.length && /^\s*\|?\s*:?-{2,}/.test(L[i + 1])) {
      flushP(); flushL(); const head = cells(ln); i += 2; const rows = [];
      while (i < L.length && /^\s*\|/.test(L[i])) rows.push(cells(L[i++]));
      h += `<table><thead><tr>${head.map(c => `<th>${c}</th>`).join("")}</tr></thead><tbody>${rows.map(r => `<tr>${r.map(c => `<td>${c}</td>`).join("")}</tr>`).join("")}</tbody></table>`; continue;
    }
    if ((m = ln.match(/^\s*&gt;\s?(.*)$/))) { flushP(); flushL(); const q2 = [m[1]]; i++; while (i < L.length && (m = L[i].match(/^\s*&gt;\s?(.*)$/))) { q2.push(m[1]); i++; } h += `<blockquote>${mdInline(q2.join(" "))}</blockquote>`; continue; }
    if ((m = ln.match(/^\s*([-*+]|\d+[.)])\s+(.*)$/))) { flushP(); const t = /\d/.test(m[1]) ? "ol" : "ul"; if (list && list.t !== t) flushL(); if (!list) list = { t, items: [] }; list.items.push(m[2].replace(/^\[( |x)\]\s/i, (s, x) => (x.trim() ? "☑ " : "☐ "))); i++; continue; }
    if (!ln.trim()) { flushP(); flushL(); i++; continue; }
    if (list && /^\s{2,}\S/.test(ln)) { list.items[list.items.length - 1] += " " + ln.trim(); i++; continue; }
    flushL(); para.push(ln.trim()); i++;
  }
  flushP(); flushL(); return h;
}
$("#pvClose").onclick = closePcViewer;
// Build 63: a click on the empty space around the file closes it too; dragging a zoomed picture
// doesn't. The press is remembered because dragging hands the pointer to the stage itself.
let pvDown = null;
pvBody.addEventListener("pointerdown", e => { pvDown = { t: e.target, x: e.clientX, y: e.clientY }; }, true);
pvBody.addEventListener("click", e => {
  const d = pvDown; pvDown = null;
  if (e.target !== pvBody || !d || d.t !== pvBody || Math.hypot(e.clientX - d.x, e.clientY - d.y) > 5) return;
  closePcViewer();
});
$("#pvPrev").onclick = () => pvStep(-1); $("#pvNext").onclick = () => pvStep(1);
$("#pvWin").onclick = () => { const it = PV.list[PV.i]; if (it) openWithWindows(it); };
document.addEventListener("keydown", e => {
  if (pcv.hidden || !pwEl.hidden) return;
  if (e.key === "Escape") { e.preventDefault(); if (PV.g3 && PV.g3.esc && PV.g3.esc()) return; closePcViewer(); return; }
  if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === "f" && !pvFind.hidden) { e.preventDefault(); pvQ.focus(); pvQ.select(); return; }
  if (e.target.closest && e.target.closest("input,textarea,select")) return;
  if (e.key === "ArrowRight") { e.preventDefault(); pvStep(1); } else if (e.key === "ArrowLeft") { e.preventDefault(); pvStep(-1); }
  else if (PV.z && (e.key === "+" || e.key === "=")) zTo(PV.z.s * 1.25); else if (PV.z && e.key === "-") zTo(PV.z.s * 0.8); else if (PV.z && e.key === "0") zFit();
}, true);

/* tools: Compare folders and Find duplicate files, shown in their own panel */
const toolEl = $("#tool"), tlBody = $("#tlBody"), tlActs = $("#tlActs");
function openTool(title) { $("#tlName").textContent = title; tlActs.innerHTML = ""; tlBody.innerHTML = '<div class="empty">Working…</div>'; toolEl.hidden = false; requestAnimationFrame(() => toolEl.classList.add("on")); $("#tlClose").focus(); }
function closeTool() { toolEl.classList.remove("on"); setTimeout(() => { toolEl.hidden = true; tlBody.innerHTML = ""; }, 200); }
$("#tlClose").onclick = closeTool;
document.addEventListener("keydown", e => { if (!toolEl.hidden && pcv.hidden && pwEl.hidden && scrim.hidden && e.key === "Escape") closeTool(); });
const tlRow = (icon, name, meta) => `<div class="trow"><div class="tic">${icon}</div><div class="tnm"><div>${esc(name)}</div><div class="meta">${esc(meta)}</div></div></div>`;
async function compareFolders(p, o) {
  if (!realPath(p) || !realPath(o)) return;
  const A = paneLabel(p), B = paneLabel(o);
  openTool(`Compare ${A} and ${B}`);
  let r; try { r = await api(`/_nx_ui/pc/compare?a=${q(p.path)}&b=${q(o.path)}`); } catch (e) { tlBody.innerHTML = ""; const d = document.createElement("div"); d.className = "empty"; d.textContent = why(e); tlBody.appendChild(d); return; }
  const ic = it => it.dir ? SVG.folder : badgeHTML(ext(it.rel));
  const differs = d => d.why === "kind" ? "A folder on one side, a file on the other" : d.why === "size" ? `${fmtSize(d.a_size)} in ${A}, ${fmtSize(d.b_size)} in ${B}` : `Modified ${fmtDate(d.a_mtime)} in ${A}, ${fmtDate(d.b_mtime)} in ${B}`;
  const sec = (title, n, rows) => `<section class="tsec"><h4>${esc(title)} <span>${n}</span></h4>${rows || '<div class="meta tnone">None</div>'}</section>`;
  const c = r.counts;
  tlBody.innerHTML = `<div class="tsum">${c.only_a + c.only_b + r.differ.length === 0 ? "These folders match." : `${r.differ.length} different, ${c.only_a} only in ${esc(A)}, ${c.only_b} only in ${esc(B)}, ${c.same} the same.`}${r.truncated ? " These folders are very large, so not everything was compared." : ""}</div>`
    + sec("Different", r.differ.length, r.differ.map(d => tlRow(ic(d), d.rel, differs(d))).join(""))
    + sec(`Only in ${A}`, c.only_a, r.only_a.map(i => tlRow(ic(i), i.rel, i.dir ? "Folder" : `${fmtSize(i.size)} · ${fmtDate(i.mtime)}`)).join(""))
    + sec(`Only in ${B}`, c.only_b, r.only_b.map(i => tlRow(ic(i), i.rel, i.dir ? "Folder" : `${fmtSize(i.size)} · ${fmtDate(i.mtime)}`)).join(""));
}
async function findDuplicates(p) {
  if (!realPath(p)) return;
  const id = await startJob("/_nx_ui/pc/duplicates", { path: p.path }, "Couldn't look for duplicates");
  if (!id) return;
  toast("ok", `Looking for duplicate files in ${paneLabel(p)}…`);
  const t = await onJobEnd(id);
  if (!t || t.state !== "done" || !t.result) return;
  showDuplicates(p, t.result);
}
function showDuplicates(p, r) {
  openTool(`Duplicates in ${paneLabel(p)}`);
  if (!r.groups.length) { tlBody.innerHTML = `<div class="empty">No duplicate files here. ${r.checked} files checked.</div>`; return; }
  tlActs.innerHTML = `<button class="btn gray sm" id="dpAuto">Tick all but the newest</button><button class="btn red sm" id="dpDel" disabled>Move to Recycle Bin</button>`;
  tlBody.innerHTML = `<div class="tsum">${r.group_count} sets of identical files. Removing the extra copies frees ${fmtSize(r.wasted)}.${r.truncated ? " Only the largest 1,000 sets are shown." : ""} Tick the copies you don't need.</div>`
    + r.groups.map((g, gi) => `<section class="tsec dgrp"><h4>${g.files.length} copies <span>${esc(fmtSize(g.size))} each</span></h4>${g.files.map((f, fi) => `<label class="trow dfile"><input type="checkbox" data-g="${gi}" data-f="${fi}"><div class="tic">${badgeHTML(ext(f.name))}</div><div class="tnm"><div>${esc(f.name)}</div><div class="meta">${esc(f.folder)} · ${esc(fmtDate(f.mtime))}</div></div></label>`).join("")}</section>`).join("");
  const boxes = () => $$("input[type=checkbox]", tlBody);
  const upd = () => { const n = boxes().filter(b => b.checked && !b.disabled).length; const b = $("#dpDel"); b.disabled = !n; b.textContent = n ? `Move ${n} to Recycle Bin` : "Move to Recycle Bin"; };
  tlBody.onchange = upd;
  $("#dpAuto").onclick = () => { boxes().forEach(b => { if (!b.disabled) b.checked = +b.dataset.f > 0; }); upd(); };
  $("#dpDel").onclick = async () => {
    const picked = boxes().filter(b => b.checked && !b.disabled);
    const groups = new Map(); picked.forEach(b => groups.set(+b.dataset.g, (groups.get(+b.dataset.g) || 0) + 1));
    for (const [gi, n] of groups) { const left = boxes().filter(b => +b.dataset.g === gi && !b.disabled).length; if (n >= left) { toast("warn", "Keep at least one copy in each set."); sfx("error"); return; } }
    const files = picked.map(b => r.groups[+b.dataset.g].files[+b.dataset.f]);
    if (!(await confirmDlg(`Move ${files.length === 1 ? `“${files[0].name}”` : files.length + " files"} to the Recycle Bin?`, "You can restore them from the Recycle Bin later.", "Move"))) return;
    try {
      // Build 84: each one goes only while it and a copy of its set that stays are still as the search saw them. A date from
      // the moment of the search can't show that, so the PC compares the bytes again (0).
      const twins = {}, seen = f => f.mtime < r.at - 2 ? f.mtime : 0;
      picked.forEach(b => {
        const g = r.groups[+b.dataset.g];
        const stay = boxes().filter(x => x.dataset.g === b.dataset.g && !x.checked && !x.disabled).slice(0, 2).map(x => g.files[+x.dataset.f]);
        twins[g.files[+b.dataset.f].path] = stay.map(f => ({ path: f.path, size: g.size, mtime: seen(f), own: seen(g.files[+b.dataset.f]) }));
      });
      const done = await pcDelete(files, { permanent: false, twins });
      const gone = new Set(done.gone.map(i => i.path));
      picked.forEach((b, i) => { if (gone.has(files[i].path)) { b.checked = false; b.disabled = true; b.closest(".trow").classList.add("gone2"); } });
      if (gone.size) sfx("fDelete");
      upd(); P.forEach(x => { if (realPath(x)) refresh(x); });
      await sayWhatStayed([...done.stayed, ...done.unclear], "moved");
    } catch (e) { fail(e, "Couldn't move them"); }
  };
}

/* ===== Build 63: selecting several items =====
   Shift + click selects a range, Ctrl + click adds or removes one, Ctrl + A selects all, and
   dragging a box selects what it touches (with Ctrl, adds to the selection).
   Works in This PC, iPhone Files and Photos. */
function selectRange(root, itemSel, from, to, keep) {
  const [a, b] = [Math.min(from, to), Math.max(from, to)];
  $$(itemSel, root).forEach(n => { const i = +n.dataset.i; if (i >= a && i <= b) n.classList.add("sel"); else if (!keep) n.classList.remove("sel"); });
}
let boxEnded = 0;
function boxJustEnded() { if (Date.now() - boxEnded < 250) { boxEnded = 0; return true; } return false; }
/* Build 86: as in Windows Explorer a box begins anywhere in a row that isn't the icon or the name. There the file is dragged. iPhone Files has
   nothing to drag, so there a box begins on them too. Tiles are dragged as before. At the edge the list scrolls, and the box stays where it began
   in the list. */
function boxMay(e, item) {
  if (!item) return true;
  if (e.pointerType === "touch" || !item.matches(".row")) return false;
  return !item.draggable || !e.target.closest(".row>div:first-child,.row .nm");
}
const BOX_EDGE = 26;
/* How far the list moves in one picture: faster the further out the mouse is. 0 inside. */
function boxStep(y, top, bottom) {
  const out = y < top + BOX_EDGE ? y - top - BOX_EDGE : y > bottom - BOX_EDGE ? y - bottom + BOX_EDGE : 0;
  return Math.sign(out) * Math.min(28, Math.ceil(Math.abs(out) / 4));
}
function boxSelect(area, itemSel, rootOf, done) {
  area.addEventListener("pointerdown", e => {
    if (e.button !== 0 || e.target.closest("input,button,select,textarea,a,.crumb")) return;
    const item = e.target.closest(itemSel); if (!boxMay(e, item)) return;
    const root = rootOf(e); if (!root || !(root === e.target || root.contains(e.target) || e.target.contains(root))) return;
    const list = root.closest(".scroll-y") || root;
    const sx = e.clientX + list.scrollLeft, sy = e.clientY + list.scrollTop, add = e.ctrlKey || e.metaKey;
    const base = new Set($$(itemSel, root).filter(n => n.classList.contains("sel")));
    let box = null, raf = 0, ex = e.clientX, ey = e.clientY;
    // Otherwise Chromium takes the movement for a drag of the file.
    const dragged = item && item.draggable; if (dragged) item.draggable = false;
    const paint = () => {
      raf = 0;
      const see = list.getBoundingClientRect(), step = boxStep(ey, see.top, see.bottom), was = list.scrollTop;
      if (step) list.scrollTop = was + step;
      const x = sx - list.scrollLeft, y = sy - list.scrollTop;
      const l = Math.min(x, ex), t = Math.min(y, ey), r = Math.max(x, ex), b = Math.max(y, ey), top = Math.max(t, see.top), low = Math.min(b, see.bottom);
      Object.assign(box.style, { left: l + "px", top: top + "px", width: r - l + "px", height: Math.max(0, low - top) + "px" });
      const all = $$(itemSel, root), hits = all.map(n => { const q = n.getBoundingClientRect(); return q.left < r && q.right > l && q.top < b && q.bottom > t; });
      all.forEach((n, i) => n.classList.toggle("sel", add ? base.has(n) !== hits[i] : hits[i]));
      if (step && list.scrollTop !== was) again();
    };
    const again = () => { if (box && !raf) raf = requestAnimationFrame(paint); };
    const mv = ev => {
      const x = ex, y = ey; ex = ev.clientX; ey = ev.clientY;
      if (!box) {
        if (Math.hypot(ex + list.scrollLeft - sx, ey + list.scrollTop - sy) < 5) { ex = x; ey = y; return; }
        box = document.createElement("div"); box.className = "selbox"; document.body.appendChild(box);
        try { area.setPointerCapture(e.pointerId); } catch (_) {}
      }
      again();
    };
    const end = () => {
      area.removeEventListener("pointermove", mv); area.removeEventListener("pointerup", end); area.removeEventListener("pointercancel", end); list.removeEventListener("scroll", again);
      if (dragged) item.draggable = true;
      if (!box) return;
      if (raf) { cancelAnimationFrame(raf); paint(); cancelAnimationFrame(raf); raf = 0; }
      box.parentNode && box.parentNode.removeChild(box); box = null; boxEnded = Date.now(); done(root);
    };
    area.addEventListener("pointermove", mv); area.addEventListener("pointerup", end); area.addEventListener("pointercancel", end); list.addEventListener("scroll", again);
  });
}
boxSelect(panesEl, ".row,.thumb", e => { const pane = e.target.closest(".pane"); if (!pane || !pane._p || !e.target.closest(".list,.grid")) return null; lastPane = pane._p; return pane._p.body; }, () => sfx("sel"));
boxSelect(fiList, ".row", () => fiList, () => { sfx("sel"); fiSelUI(); });
boxSelect(phScroll, ".thumb[data-i]", () => phGrid, () => { PH.sel = new Set($$(".thumb.sel[data-i]", phGrid).map(n => +n.dataset.i)); sfx("sel"); phSelUI(); });


/* Build 65: measuring in the 3D view, ported from the iPhone app's App/MeshMeasure.swift: the same rules,
   tolerances and wording (with "click" for "tap"). Points are [x, y, z] in model millimetres. */
const MM = (() => {
  const dot = (a, b) => a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
  const sub = (a, b) => [a[0] - b[0], a[1] - b[1], a[2] - b[2]];
  const add = (a, b) => [a[0] + b[0], a[1] + b[1], a[2] + b[2]];
  const mul = (a, s) => [a[0] * s, a[1] * s, a[2] * s];
  const cross = (a, b) => [a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]];
  const len = a => Math.hypot(a[0], a[1], a[2]);
  const dist = (a, b) => len(sub(a, b));
  const norm = a => { const l = len(a); return l > 0 ? mul(a, 1 / l) : [0, 0, 0]; };
  const clamp01 = x => Math.min(Math.max(x, 0), 1);
  const rad = d => d * Math.PI / 180;
  const f = (v, n) => v.toFixed(n);
  // Faces or edges that differ by less than 1° are parallel.
  const PARALLEL = Math.cos(rad(1));

  const deltaText = (a, b) => `ΔX ${f(Math.abs(b[0] - a[0]), 2)} · ΔY ${f(Math.abs(b[1] - a[1]), 2)} · ΔZ ${f(Math.abs(b[2] - a[2]), 2)} mm`;
  const pointText = (a, b) => `Distance ${f(dist(a, b), 3)} mm\n` + deltaText(a, b);
  // Parallel faces give the gap between their planes; other faces give the angle between them.
  function faceText(a, b) {
    const c = dot(a.normal, b.normal);
    if (Math.abs(c) >= PARALLEL) {
      const shared = norm(add(a.normal, c < 0 ? mul(b.normal, -1) : b.normal));
      return `Gap between faces ${f(Math.abs(dot(sub(b.point, a.point), shared)), 3)} mm\nParallel faces`;
    }
    const angle = Math.acos(Math.min(Math.max(c, -1), 1)) * 180 / Math.PI;
    return `Angle between faces ${f(angle, 1)}°\nPoint distance ${f(dist(a.point, b.point), 3)} mm`;
  }
  const circleText = c => `Diameter ${f(c.radius * 2, 3)} mm\nRadius ${f(c.radius, 3)} mm`;
  const edgeDir = e => { const d = sub(e.end, e.start), l = len(d); return l > 0 ? mul(d, 1 / l) : [1, 0, 0]; };
  // Square across for parallel edges, otherwise between the closest points of the two edges.
  function edgeLink(a, b) {
    const da = edgeDir(a), db = edgeDir(b);
    if (Math.abs(dot(da, db)) >= PARALLEL) {
      const offset = sub(b.start, a.start), across = sub(offset, mul(da, dot(offset, da)));
      return { from: a.start, to: add(a.start, across), parallel: true };
    }
    const pair = closestPoints(a.start, a.end, b.start, b.end);
    return { from: pair[0], to: pair[1], parallel: false };
  }
  function edgeText(a, b) {
    const link = edgeLink(a, b), d = dist(link.from, link.to);
    if (link.parallel) return `Distance between edges ${f(d, 3)} mm · parallel\n` + deltaText(link.from, link.to);
    const angle = Math.acos(Math.min(Math.abs(dot(edgeDir(a), edgeDir(b))), 1)) * 180 / Math.PI;
    return `Closest distance ${f(d, 3)} mm · angle ${f(angle, 1)}°\n` + deltaText(link.from, link.to);
  }
  const twoCirclesText = (a, b) => `Centre distance ${f(dist(a.center, b.center), 3)} mm · Ø ${f(a.radius * 2, 2)} / ${f(b.radius * 2, 2)}\n` + deltaText(a.center, b.center);
  const roundEdgeText = e => e.closed ? circleText(e.circle) : `Arc radius ${f(e.circle.radius, 3)} mm\nDiameter ${f(e.circle.radius * 2, 3)} mm`;
  function missText(circle, nearest) {
    const first = circle ? "No round edge under the pointer" : "No edge under the pointer";
    return nearest == null ? first + "\nClick the model on or right next to an edge" : first + `\nThe nearest edge is ${f(nearest, 2)} mm from where you clicked`;
  }

  // The closest points between the segments p1–q1 and p2–q2.
  function closestPoints(p1, q1, p2, q2) {
    const d1 = sub(q1, p1), d2 = sub(q2, p2), r = sub(p1, p2);
    const a = dot(d1, d1), e = dot(d2, d2), ff = dot(d2, r), tiny = 1e-12;
    if (a <= tiny && e <= tiny) return [p1, p2];
    let s = 0, t = 0;
    if (a <= tiny) t = clamp01(ff / e);
    else {
      const c = dot(d1, r);
      if (e <= tiny) s = clamp01(-c / a);
      else {
        const b = dot(d1, d2), den = a * e - b * b;
        s = den > tiny ? clamp01((b * ff - c * e) / den) : 0;
        t = (b * s + ff) / e;
        if (t < 0) { t = 0; s = clamp01(-c / a); } else if (t > 1) { t = 1; s = clamp01((b - c) / a); }
      }
    }
    return [add(p1, mul(d1, s)), add(p2, mul(d2, t))];
  }
  // The point of triangle abc nearest to p.
  function closestPoint(p, a, b, c) {
    const ab = sub(b, a), ac = sub(c, a), ap = sub(p, a);
    const d1 = dot(ab, ap), d2 = dot(ac, ap);
    if (d1 <= 0 && d2 <= 0) return a;
    const bp = sub(p, b), d3 = dot(ab, bp), d4 = dot(ac, bp);
    if (d3 >= 0 && d4 <= d3) return b;
    const vc = d1 * d4 - d3 * d2;
    if (vc <= 0 && d1 >= 0 && d3 <= 0) return add(a, mul(ab, d1 / (d1 - d3)));
    const cp = sub(p, c), d5 = dot(ab, cp), d6 = dot(ac, cp);
    if (d6 >= 0 && d5 <= d6) return c;
    const vb = d5 * d2 - d1 * d6;
    if (vb <= 0 && d2 >= 0 && d6 <= 0) return add(a, mul(ac, d2 / (d2 - d6)));
    const va = d3 * d6 - d5 * d4, e1 = d4 - d3, e2 = d5 - d6;
    if (va <= 0 && e1 >= 0 && e2 >= 0) return add(b, mul(sub(c, b), e1 / (e1 + e2)));
    const sum = va + vb + vc;
    if (sum === 0) return a;
    return add(a, add(mul(ab, vb / sum), mul(ac, vc / sum)));
  }

  // The eigenvector of the smallest eigenvalue of a symmetric 3×3 matrix (Jacobi rotations).
  function leastEigenvector(m) {
    const a = m.map(r => r.slice()), v = [[1, 0, 0], [0, 1, 0], [0, 0, 1]];
    for (let it = 0; it < 50; it++) {
      let p = 0, q = 1, largest = Math.abs(a[0][1]);
      if (Math.abs(a[0][2]) > largest) { largest = Math.abs(a[0][2]); p = 0; q = 2; }
      if (Math.abs(a[1][2]) > largest) { largest = Math.abs(a[1][2]); p = 1; q = 2; }
      if (largest < 1e-12) break;
      const theta = (a[q][q] - a[p][p]) / (2 * a[p][q]);
      const t = (theta >= 0 ? 1 : -1) / (Math.abs(theta) + Math.sqrt(theta * theta + 1));
      const c = 1 / Math.sqrt(t * t + 1), s = t * c;
      for (let k = 0; k < 3; k++) { const akp = a[k][p], akq = a[k][q]; a[k][p] = c * akp - s * akq; a[k][q] = s * akp + c * akq; }
      for (let k = 0; k < 3; k++) { const apk = a[p][k], aqk = a[q][k]; a[p][k] = c * apk - s * aqk; a[q][k] = s * apk + c * aqk; }
      for (let k = 0; k < 3; k++) { const vkp = v[k][p], vkq = v[k][q]; v[k][p] = c * vkp - s * vkq; v[k][q] = s * vkp + c * vkq; }
    }
    let small = 0;
    for (let i = 1; i < 3; i++) if (a[i][i] < a[small][small]) small = i;
    const vec = [v[0][small], v[1][small], v[2][small]], l = len(vec);
    return l > 0 ? mul(vec, 1 / l) : null;
  }
  const scatter = (vs, center) => {
    const m = [[0, 0, 0], [0, 0, 0], [0, 0, 0]];
    for (const p of vs) { const d = center ? sub(p, center) : p; for (let r = 0; r < 3; r++) for (let c = 0; c < 3; c++) m[r][c] += d[r] * d[c]; }
    return m;
  };
  // The direction square to the plane a set of points lies in.
  function planeNormal(points) {
    if (points.length < 3) return null;
    let mid = [0, 0, 0]; for (const p of points) mid = add(mid, p); mid = mul(mid, 1 / points.length);
    return leastEigenvector(scatter(points, mid));
  }
  // The axis that a set of surface normals turn around: the direction they vary least in.
  const normalAxis = normals => leastEigenvector(scatter(normals, null));
  function solve3(m, b) {
    const a = m.map(r => r.slice()), x = b.slice();
    for (let col = 0; col < 3; col++) {
      let pivot = col;
      for (let r = col + 1; r < 3; r++) if (Math.abs(a[r][col]) > Math.abs(a[pivot][col])) pivot = r;
      if (Math.abs(a[pivot][col]) <= 1e-12) return null;
      [a[col], a[pivot]] = [a[pivot], a[col]]; [x[col], x[pivot]] = [x[pivot], x[col]];
      for (let row = 0; row < 3; row++) {
        if (row === col) continue;
        const k = a[row][col] / a[col][col];
        for (let j = col; j < 3; j++) a[row][j] -= k * a[col][j];
        x[row] -= k * x[col];
      }
    }
    return [x[0] / a[0][0], x[1] / a[1][1], x[2] / a[2][2]];
  }
  // Least-squares circle through points seen along `axis`. Null when the points don't lie on a circle.
  function fitCircle(points, axis) {
    if (points.length < 3) return null;
    const w = norm(axis), helper = Math.abs(w[0]) < 0.9 ? [1, 0, 0] : [0, 1, 0];
    const u = norm(cross(w, helper)), v = cross(w, u);
    let origin = [0, 0, 0]; for (const p of points) origin = add(origin, p); origin = mul(origin, 1 / points.length);
    const ata = [[0, 0, 0], [0, 0, 0], [0, 0, 0]], atb = [0, 0, 0], flat = [];
    for (const p of points) {
      const d = sub(p, origin), x = dot(d, u), y = dot(d, v), row = [x, y, 1], rhs = -(x * x + y * y);
      flat.push([x, y]);
      for (let i = 0; i < 3; i++) { atb[i] += row[i] * rhs; for (let j = 0; j < 3; j++) ata[i][j] += row[i] * row[j]; }
    }
    const sol = solve3(ata, atb);
    if (!sol) return null;
    const cx = -sol[0] / 2, cy = -sol[1] / 2, r2 = cx * cx + cy * cy - sol[2];
    if (!(r2 > 0)) return null;
    const r = Math.sqrt(r2);
    // Every point should sit on the circle: allow 3% of the radius, at least 0.02 mm.
    let worst = 0;
    for (const [x, y] of flat) worst = Math.max(worst, Math.abs(Math.hypot(x - cx, y - cy) - r));
    if (worst > Math.max(r * 0.03, 0.02)) return null;
    const c3 = add(origin, add(mul(u, cx), mul(v, cy)));
    // The centre halfway along the round surface's length.
    let lo = Infinity, hi = -Infinity;
    for (const p of points) { const h = dot(sub(p, c3), w); lo = Math.min(lo, h); hi = Math.max(hi, h); }
    return { center: add(c3, mul(w, (lo + hi) / 2)), axis: w, radius: r };
  }
  // Whether points run along one straight line, within 0.5% of its length (at least 0.01 mm).
  function isStraight(points) {
    if (!points.length) return true;
    const first = points[0], span = sub(points[points.length - 1], first), l = len(span);
    if (!(l > 0)) return false;
    const dir = mul(span, 1 / l), allowed = Math.max(0.01, l * 0.005);
    for (const p of points) { const d = sub(p, first); if (len(sub(d, mul(dir, dot(d, dir)))) > allowed) return false; }
    return true;
  }
  // The circle a curved edge follows, or null when the edge is straight or not part of a circle.
  function roundEdge(points, closed) {
    if (points.length < 5 || isStraight(points)) return null;
    const axis = planeNormal(points); if (!axis) return null;
    const circle = fitCircle(points, axis);
    return circle ? { points, closed, circle } : null;
  }

  /* A triangle mesh with welded vertices (STL files repeat them for every triangle). `raw` holds 9 floats
     per triangle, as the engine sends them. Hash tables and flat lists keep a model of a million triangles
     to a second or two. */
  const pow2 = n => { let c = 1024; while (c < n) c *= 2; return c; };
  // Spreads keys over a hash table (the last steps of MurmurHash3).
  const mix = h => { h = Math.imul(h ^ (h >>> 16), 0x85EBCA6B); h = Math.imul(h ^ (h >>> 13), 0xC2B2AE35); return h ^ (h >>> 16); };
  // Welding at 1/1000 mm: corners that land on the same spot become one vertex. (Each step is its own
  // function, so the browser can speed up each loop on its own.)
  function weld(raw, nc) {
    const cap = pow2(nc * 2), mask = cap - 1, slot = new Int32Array(cap).fill(-1);
    const qx = new Int32Array(nc), qy = new Int32Array(nc), qz = new Int32Array(nc), pos = new Float64Array(nc * 3), remap = new Int32Array(nc);
    let nv = 0;
    for (let i = 0; i < nc; i++) {
      const x = raw[i * 3], y = raw[i * 3 + 1], z = raw[i * 3 + 2];
      const ix = Math.round(x * 1000) | 0, iy = Math.round(y * 1000) | 0, iz = Math.round(z * 1000) | 0;
      let h = mix(ix ^ mix(iy ^ mix(iz))) & mask;
      for (;;) {
        const id = slot[h];
        if (id < 0) { slot[h] = nv; qx[nv] = ix; qy[nv] = iy; qz[nv] = iz; pos[nv * 3] = x; pos[nv * 3 + 1] = y; pos[nv * 3 + 2] = z; remap[i] = nv++; break; }
        if (qx[id] === ix && qy[id] === iy && qz[id] === iz) { remap[i] = id; break; }
        h = (h + 1) & mask;
      }
    }
    return { pos: pos.slice(0, nv * 3), nv, remap };
  }
  function faceNormals(tri, pos, nt) {
    const nrm = new Float64Array(nt * 3);
    for (let i = 0; i < nt; i++) {
      const a = tri[i * 3] * 3, b = tri[i * 3 + 1] * 3, c = tri[i * 3 + 2] * 3;
      const ux = pos[b] - pos[a], uy = pos[b + 1] - pos[a + 1], uz = pos[b + 2] - pos[a + 2], vx = pos[c] - pos[a], vy = pos[c + 1] - pos[a + 1], vz = pos[c + 2] - pos[a + 2];
      const nx = uy * vz - uz * vy, ny = uz * vx - ux * vz, nz = ux * vy - uy * vx, l = Math.hypot(nx, ny, nz);
      if (l > 0) { nrm[i * 3] = nx / l; nrm[i * 3 + 1] = ny / l; nrm[i * 3 + 2] = nz / l; }
    }
    return nrm;
  }
  // Edges: each triangle side once, with the triangles on it (flat lists: where each edge's triangles start).
  function sides(tri, nt) {
    const ecap = pow2(nt * 6), emask = ecap - 1, eslot = new Int32Array(ecap).fill(-1);
    const eu = new Int32Array(nt * 3), ev = new Int32Array(nt * 3), side = new Int32Array(nt * 3), ecount = new Int32Array(nt * 3);
    let ne = 0;
    for (let h = 0; h < nt * 3; h++) {
      const t = (h / 3) | 0, k = h - t * 3, p = tri[h], q = tri[t * 3 + (k + 1) % 3], u = p < q ? p : q, v = p < q ? q : p;
      let s = mix(u ^ mix(v)) & emask;
      for (;;) {
        const id = eslot[s];
        if (id < 0) { eslot[s] = ne; eu[ne] = u; ev[ne] = v; side[h] = ne++; break; }
        if (eu[id] === u && ev[id] === v) { side[h] = id; break; }
        s = (s + 1) & emask;
      }
      ecount[side[h]]++;
    }
    const estart = new Int32Array(ne + 1);
    for (let e = 0; e < ne; e++) estart[e + 1] = estart[e] + ecount[e];
    const efaces = new Int32Array(nt * 3), fill = estart.slice(0, ne);
    for (let h = 0; h < nt * 3; h++) efaces[fill[side[h]]++] = (h / 3) | 0;
    return { eslot, emask, eu, ev, side, estart, efaces, ne };
  }
  // A sharp edge: the open edge of a surface, or a fold of more than 30°.
  function sharpOf(m) {
    const sharpCos = Math.cos(rad(30)), { ne, estart, efaces, eu, ev, nrm } = m, sharp = new Uint8Array(ne), list = [];
    for (let e = 0; e < ne; e++) {
      const n = estart[e + 1] - estart[e];
      let bent = n !== 2;
      if (!bent) { const a = efaces[estart[e]] * 3, b = efaces[estart[e] + 1] * 3; bent = Math.abs(nrm[a] * nrm[b] + nrm[a + 1] * nrm[b + 1] + nrm[a + 2] * nrm[b + 2]) < sharpCos; }
      if (bent) { sharp[e] = 1; list.push(eu[e], ev[e]); }
    }
    return { sharp, sharpEdges: Int32Array.from(list) };
  }
  // The edges at each vertex.
  function vertexEdges(eu, ev, ne, nv) {
    const vstart = new Int32Array(nv + 1);
    for (let e = 0; e < ne; e++) { vstart[eu[e] + 1]++; vstart[ev[e] + 1]++; }
    for (let i = 0; i < nv; i++) vstart[i + 1] += vstart[i];
    const vedges = new Int32Array(ne * 2), vfill = vstart.slice(0, nv);
    for (let e = 0; e < ne; e++) { vedges[vfill[eu[e]]++] = e; vedges[vfill[ev[e]]++] = e; }
    return { vstart, vedges };
  }
  class Mesh {
    constructor(raw) {
      const nr = Math.floor(raw.length / 9), w = weld(raw, nr * 3), remap = w.remap;
      this.pos = w.pos; this.nv = w.nv;
      const tri = new Int32Array(nr * 3), fromRaw = new Int32Array(nr).fill(-1);
      let nt = 0;
      for (let i = 0; i < nr; i++) {
        const a = remap[i * 3], b = remap[i * 3 + 1], c = remap[i * 3 + 2];
        if (a === b || b === c || a === c) continue;
        fromRaw[i] = nt; tri[nt * 3] = a; tri[nt * 3 + 1] = b; tri[nt * 3 + 2] = c; nt++;
      }
      this.tri = tri.slice(0, nt * 3); this.fromRaw = fromRaw;
      this.nrm = faceNormals(this.tri, this.pos, nt);
      Object.assign(this, sides(this.tri, nt));
      Object.assign(this, sharpOf(this));
      Object.assign(this, vertexEdges(this.eu, this.ev, this.ne, this.nv));
    }
    // The edge between two vertices, or -1.
    edge(u, v) {
      const a = Math.min(u, v), b = Math.max(u, v);
      for (let s = mix(a ^ mix(b)) & this.emask; ; s = (s + 1) & this.emask) {
        const id = this.eslot[s]; if (id < 0) return -1;
        if (this.eu[id] === a && this.ev[id] === b) return id;
      }
    }
    // The triangles that share a side with triangle t.
    neighbours(t, fn) {
      for (let k = 0; k < 3; k++) {
        const e = this.side[t * 3 + k];
        for (let j = this.estart[e]; j < this.estart[e + 1]; j++) if (this.efaces[j] !== t) fn(this.efaces[j]);
      }
    }
    // The vertices joined to v by an edge, with whether that edge is sharp.
    links(v, fn) { for (let j = this.vstart[v]; j < this.vstart[v + 1]; j++) { const e = this.vedges[j]; if (fn(this.eu[e] === v ? this.ev[e] : this.eu[e], this.sharp[e] === 1) === false) return; } }
    get count() { return this.tri.length / 3; }
    P(v) { return [this.pos[v * 3], this.pos[v * 3 + 1], this.pos[v * 3 + 2]]; }
    N(t) { return [this.nrm[t * 3], this.nrm[t * 3 + 1], this.nrm[t * 3 + 2]]; }
    ndot(a, b) { return this.nrm[a * 3] * this.nrm[b * 3] + this.nrm[a * 3 + 1] * this.nrm[b * 3 + 1] + this.nrm[a * 3 + 2] * this.nrm[b * 3 + 2]; }
    corners(t) { return [this.P(this.tri[t * 3]), this.P(this.tri[t * 3 + 1]), this.P(this.tri[t * 3 + 2])]; }
    distanceTo(p, t) { const [a, b, c] = this.corners(t); return dist(p, closestPoint(p, a, b, c)); }
    nearest(p) { let best = -1, bd = Infinity; for (let i = 0; i < this.count; i++) { const d = this.distanceTo(p, i); if (d < bd) { bd = d; best = i; } } return best < 0 ? null : best; }
    // The clicked triangle: the one the ray hit when it is really there, otherwise the nearest.
    clicked(rawIndex, p) {
      if (rawIndex >= 0 && rawIndex < this.fromRaw.length) { const w = this.fromRaw[rawIndex]; if (w >= 0 && this.distanceTo(p, w) <= 0.05) return w; }
      return this.nearest(p);
    }
    /* Triangles joined to `start` while the surface bends by less than `maxBend` degrees from one triangle
       to the next and `keep` allows them. Normals are compared either way round. */
    region(start, maxBend, limit = 60000, keep = () => true) {
      if (start == null || start < 0 || start >= this.count || !keep(start)) return [];
      const minCos = Math.cos(rad(maxBend)), seen = new Set([start]), queue = [start];
      for (let head = 0; head < queue.length && queue.length < limit; head++) {
        const cur = queue[head];
        this.neighbours(cur, n => {
          if (seen.has(n) || Math.abs(this.ndot(cur, n)) < minCos || !keep(n)) return;
          seen.add(n); queue.push(n);
        });
      }
      return queue;
    }
    // Fits a circle to the round surface around `start`. Null when the surface is flat or isn't round.
    circleAround(start) {
      const rough = this.region(start, 40);
      if (rough.length < 3) return null;
      const roughAxis = this.turningAxis(rough); if (!roughAxis) return null;
      // Only the round wall itself, where normals are square to the axis, so fillets and flat faces don't spoil it.
      const wall = this.region(start, 60, 60000, i => Math.abs(dot(this.N(i), roughAxis)) < 0.1);
      if (wall.length < 3) return null;
      const axis = normalAxis(wall.map(i => this.N(i))); if (!axis) return null;
      const first = this.N(start);
      if (!wall.some(i => len(cross(this.N(i), first)) > 0.09)) return null;
      let along = 0; for (const i of wall) along += Math.abs(dot(this.N(i), axis));
      if (along / wall.length >= 0.35) return null;
      const used = new Set(); for (const i of wall) for (let k = 0; k < 3; k++) used.add(this.tri[i * 3 + k]);
      return fitCircle([...used].map(v => this.P(v)), axis);
    }
    // The line a round surface turns around: the line most bending pairs of neighbouring triangles agree on.
    turningAxis(region) {
      const inside = new Set(region), turns = [];
      for (const i of region) this.neighbours(i, n => {
        if (n <= i || !inside.has(n)) return;
        const c = cross(this.N(i), this.N(n)), l = len(c);
        if (l > 0.017) turns.push(mul(c, 1 / l));
      });
      if (!turns.length) return null;
      const close = Math.cos(rad(3));
      const voters = turns.filter((_, k) => k % Math.max(1, Math.floor(turns.length / 3000)) === 0);
      const choices = turns.filter((_, k) => k % Math.max(1, Math.floor(turns.length / 300)) === 0);
      let best = null, bestVotes = -1;
      for (const ch of choices) { let votes = 0; for (const o of voters) if (Math.abs(dot(ch, o)) >= close) votes++; if (votes > bestVotes) { best = ch; bestVotes = votes; } }
      let sum = [0, 0, 0];
      for (const o of turns) { const d = dot(best, o); if (Math.abs(d) >= close) sum = add(sum, d < 0 ? mul(o, -1) : o); }
      const l = len(sum);
      return l > 0 ? mul(sum, 1 / l) : best;
    }
    // The whole flat face around a triangle, with its normal averaged over the face by area.
    flatFace(start, tol = 1) {
      if (start == null || start < 0 || start >= this.count) return null;
      const base = this.N(start); if (!(len(base) > 0)) return null;
      const minCos = Math.cos(rad(tol));
      const face = this.region(start, tol, 60000, i => Math.abs(dot(this.N(i), base)) >= minCos);
      let sum = [0, 0, 0];
      for (const i of face) { const [a, b, c] = this.corners(i), n = cross(sub(b, a), sub(c, a)); sum = add(sum, dot(n, base) < 0 ? mul(n, -1) : n); }
      const l = len(sum);
      return l > 0 ? { normal: mul(sum, 1 / l), triangles: face } : null;
    }
    // The open edge of a surface, or a fold of more than 30°.
    isSharp(u, v) { const e = this.edge(u, v); return e >= 0 && this.sharp[e] === 1; }
    // Follows sharp edges from u–v both ways while each step bends by less than 40°, so it goes round a curve
    // but stops at a corner. `closed` when it comes back round.
    chain(u, v) {
      const minCos = Math.cos(rad(40)), visited = new Set([u, v]);
      const walk = (vertex, previous) => {
        const path = []; let cur = vertex, before = previous;
        for (let n = 0; n < 100000; n++) {
          const inc = sub(this.P(cur), this.P(before)), il = len(inc);
          if (!(il > 0)) break;
          let step = -1, bc = -Infinity;
          this.links(cur, (o, sharp) => {
            if (o === before || !sharp) return;
            const d = sub(this.P(o), this.P(cur)), l = len(d);
            if (!(l > 0)) return;
            const c = dot(d, inc) / (l * il);
            if (c >= minCos && c > bc) { step = o; bc = c; }
          });
          if (step < 0) break;
          if (step === u || step === v) return { path, back: true };
          if (visited.has(step)) break;
          visited.add(step); path.push(step); before = cur; cur = step;
        }
        return { path, back: false };
      };
      const fwd = walk(v, u);
      if (fwd.back) return { vertices: [u, v, ...fwd.path], closed: true };
      const bwd = walk(u, v);
      return { vertices: [...bwd.path.reverse(), u, v, ...fwd.path], closed: false };
    }
    // Walks along sharp edges that carry on in the same straight line, and returns the last vertex.
    follow(vertex, previous, dir) {
      const straight = Math.cos(rad(2)), visited = new Set([previous, vertex]);
      let cur = vertex;
      for (let n = 0; n < 100000; n++) {
        const here = this.P(cur); let next = -1;
        this.links(cur, (o, sharp) => {
          if (visited.has(o) || !sharp) return;
          const d = sub(this.P(o), here), l = len(d);
          if (l > 0 && dot(d, dir) / l >= straight) { next = o; return false; }
        });
        if (next < 0) break;
        visited.add(next); cur = next;
      }
      return cur;
    }
    // The edge that the sharp edge u–v belongs to, end to end: round with its circle when it follows one,
    // otherwise the straight edge through u–v.
    pickEdge(u, v) {
      const found = this.chain(u, v), points = found.vertices.map(x => this.P(x));
      if (isStraight(points)) return { straight: { start: points[0], end: points[points.length - 1] } };
      const round = roundEdge(points, found.closed);
      if (round) return { round };
      const dir = norm(sub(this.P(v), this.P(u)));
      const end = this.follow(v, u, dir), begin = this.follow(u, v, mul(dir, -1));
      return { straight: { start: this.P(begin), end: this.P(end) } };
    }
  }

  /* The sharp edges nearest the pointer on screen, nearest first. `project` gives [x, y, w] in CSS pixels
     (null behind the camera). Each carries its distance in pixels and the spot on the edge nearest the pointer. */
  function screenEdges(mesh, project, touch, limit = 12) {
    const proj = new Map(), at = v => { let p = proj.get(v); if (p === undefined) { p = project(mesh.P(v)); proj.set(v, p); } return p; };
    const found = [];
    const list = mesh.sharpEdges;
    for (let k = 0; k + 1 < list.length; k += 2) {
      const u = list[k], v = list[k + 1], pa = at(u), pb = at(v);
      if (!pa || !pb) continue;
      const sx = pb[0] - pa[0], sy = pb[1] - pa[1], l2 = sx * sx + sy * sy;
      const t = l2 > 0 ? Math.min(1, Math.max(0, ((touch[0] - pa[0]) * sx + (touch[1] - pa[1]) * sy) / l2)) : 0;
      const d = Math.hypot(touch[0] - (pa[0] + sx * t), touch[1] - (pa[1] + sy * t));
      if (found.length >= limit && d >= found[found.length - 1].distance) continue;
      // A step along the screen is not the same step along the edge when one end is nearer the camera.
      const wgt = t * pa[2] + (1 - t) * pb[2], s = wgt > 0 ? t * pa[2] / wgt : t;
      const a = mesh.P(u), b = mesh.P(v);
      found.push({ u, v, distance: d, point: add(a, mul(sub(b, a), s)) });
      found.sort((x, y) => x.distance - y.distance);
      if (found.length > limit) found.length = limit;
    }
    return found;
  }

  return { dot, sub, add, mul, cross, len, dist, norm, pointText, faceText, circleText, edgeText, edgeLink, twoCirclesText, roundEdgeText, missText, closestPoints, closestPoint, fitCircle, isStraight, roundEdge, planeNormal, Mesh, screenEdges };
})();
/* Build 64: the 3D view (STL, OBJ, 3MF, STEP, IGES). The engine sends triangles and edges; WebGL draws them.
   Drag to turn, right-drag or Shift-drag to move, wheel to zoom, double-click or Fit to see all of it.
   Build 65: the tools of the iPhone app's 3D view: Measure (Point, Face, Circle, Edge), Section cut,
   Camera views and, for assemblies, Parts (select, hide, isolate). */
const pv3d = $("#pv3d"), pv3dSize = $("#pv3dSize");
function stop3d() { if (PV.g3) { PV.g3.stop(); PV.g3 = null; } pv3d.hidden = true; }
const M3_ICON = {
  measure: '<path d="M3 17L17 3l4 4L7 21z"/><path d="M7 13l2 2M10 10l2 2M13 7l2 2"/>',
  cut: '<path d="M4 20L20 4"/><rect x="3" y="3" width="18" height="18" rx="3"/>',
  views: '<path d="M12 3l8 4.5v9L12 21l-8-4.5v-9z"/><path d="M12 12l8-4.5M12 12v9M12 12L4 7.5"/>',
  parts: '<rect x="3" y="4" width="7" height="7" rx="1.5"/><rect x="14" y="13" width="7" height="7" rx="1.5"/><path d="M6.5 11v5.5H14"/>',
  print: '<path d="M6 9V3h12v6"/><rect x="3" y="9" width="18" height="8" rx="2"/><path d="M7 14h10v7H7z"/>'
};
const m3btn = (t, label) => `<button class="m3b" data-t="${t}"><svg width="17" height="17" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${M3_ICON[t]}</svg>${label}</button>`;
function m3html(hasParts, scad, print) {
  return `<canvas class="m3gl"></canvas><canvas class="m3ov"></canvas>
<div class="m3tools">${m3btn("measure", "Measure")}${m3btn("cut", "Section cut")}${m3btn("views", "Views")}${hasParts ? m3btn("parts", "Parts") : ""}${print ? m3btn("print", "Print") : ""}${scad ? '<span class="m3gap"></span>' + scadButtons(true) : ""}</div>${scad ? '<div class="m3menu" data-m="export" hidden><button data-x="step">STEP file (.step)</button><button data-x="stp">STEP file (.stp)</button><button data-x="stl">STL file (.stl)</button></div>' : ""}
<div class="m3menu" data-m="cut" hidden><button data-cut="-1">Off</button><button data-cut="0">Cut along X</button><button data-cut="1">Cut along Y</button><button data-cut="2">Cut along Z</button></div>
<div class="m3menu" data-m="views" hidden><button data-v="iso">Isometric (Fit)</button><button data-v="top">Top</button><button data-v="front">Front</button><button data-v="right">Right</button><button data-v="left">Left</button><button data-v="back">Back</button><button data-v="bottom">Bottom</button></div>
<div class="m3parts" hidden><b>Parts</b><div class="m3tree"></div><div class="m3pa"><button class="btn gray sm" data-p="hide">Hide selected</button><button class="btn gray sm" data-p="iso">Isolate selected</button><button class="btn gray sm" data-p="all">Show all</button></div></div>
${print ? '<div class="m3print" hidden><b>Print</b><div class="m3pbody"><div class="m3pnote">Reading the print settings…</div></div></div>' : ""}
<canvas class="m3globe" title="Drag to turn the model. Click an axis to look along it." aria-label="Axis globe"></canvas>
<div class="m3bottom"><div class="m3card m3meas" hidden><div class="m3modes"><button data-mode="0">Point</button><button data-mode="1">Face</button><button data-mode="2">Circle</button><button data-mode="3">Edge</button></div><div class="m3stat"></div></div><div class="m3card m3sel" hidden></div><div class="m3card m3cut" hidden><span class="m3cutl"></span>${hasParts ? '<div class="m3modes m3who"><button data-who="0">All parts</button><button data-who="1">Selected part</button></div>' : ""}<input type="range" min="0" max="1000" value="500" aria-label="Where to cut"><button class="btn gray sm" data-cut="-1">Off</button></div></div>`;
}
async function show3d(path, it, my) {
  if (ext(it.name) === "scad") return showScad(path, it, my);
  const ab = new AbortController(); PV.g3 = { stop: () => ab.abort() };
  const slow = /\.(step|stp|iges|igs)$/i.test(it.name);
  pvMsg(slow ? "Reading the model… STEP and IGES files can take a while." : "Reading the model…");
  let buf;
  try { buf = await (await api(`/_nx_ui/pc/model?path=${q(path)}`, { raw: true, signal: ab.signal })).arrayBuffer(); }
  catch (e) { if (my === PV.seq && e.name !== "AbortError") { PV.g3 = null; pvMsg(why(e)); } return; }
  if (my !== PV.seq) return;
  let m;
  try { m = parseModel(buf); } catch (e) { PV.g3 = null; pvMsg("The model couldn't be read."); return; }
  const is3mf = ext(it.name) === "3mf";
  const wrap = document.createElement("div"); wrap.className = "m3wrap"; wrap.innerHTML = m3html(m.parts.length > 0, false, is3mf);
  const cv = $("canvas.m3gl", wrap);
  const gl = cv.getContext("webgl2", { antialias: true, alpha: true, premultipliedAlpha: true, stencil: true });
  if (!gl) { PV.g3 = null; pvMsg("This PC's graphics can't show 3D here. Use Open with Windows."); return; }
  pvBody.className = "vbody pv3dstage"; pvBody.innerHTML = ""; pvBody.appendChild(wrap);
  // OBJ files usually have Y up; the others Z up (as in the iPhone app).
  PV.g3 = view3d(wrap, cv, gl, m, ext(it.name) === "obj");
  if (is3mf) printPanel3mf(wrap, PV.g3, path, my);
  if (PV.testGlobe) { const g = PV.testGlobe; PV.testGlobe = null; PV.g3.globeDrag(+g.dx || 0, +g.dy || 0); }
  const s = m.size;
  pv3dSize.textContent = `${m3n(s[0])} × ${m3n(s[1])} × ${m3n(s[2])} mm · ${m.tris.length / 9 >= 1000 ? Math.round(m.tris.length / 9000) + "k" : m.tris.length / 9} triangles` + (m.noEdges ? " · edges hidden (very detailed)" : "");
  pv3d.hidden = false;
}
const m3n = v => v >= 100 ? v.toFixed(0) : v >= 10 ? v.toFixed(1) : v.toFixed(2);
/* Build 70: the Print panel of a 3MF file. It reads what the slicer saved (printer, plates, filaments, print
   settings, and print time and weight once a plate is sliced) and shows the bed under the model at its real size,
   with a 1 cm grid. Another printer's bed can be shown for a look; the file itself is never changed. */
const BEDS = [
  { id: "a1mini", name: "Bambu Lab A1 mini", w: 180, d: 180, h: 180 },
  { id: "a1", name: "Bambu Lab A1", w: 256, d: 256, h: 256 },
  { id: "p1", name: "Bambu Lab P1P / P1S", w: 256, d: 256, h: 256 },
  { id: "x1", name: "Bambu Lab X1 / X1 Carbon / X1E", w: 256, d: 256, h: 256 },
  { id: "h2d", name: "Bambu Lab H2D", w: 350, d: 320, h: 325 }
];
async function printPanel3mf(wrap, v3, path, my) {
  const panel = $(".m3print", wrap), body = panel && $(".m3pbody", panel); if (!body) return;
  let info;
  try { info = await api(`/_nx_ui/pc/3mf-info?path=${q(path)}`); }
  catch (e) { if (my === PV.seq) body.innerHTML = `<div class="m3pnote">${esc(why(e))}</div>`; return; }
  if (my !== PV.seq || PV.g3 !== v3) return;
  const pr = info.printer || {}, own = pr.bed, plates = info.plates || [];
  const st = { plate: 0, bed: own ? "file" : (BEDS.find(b => (pr.model || "").includes(b.name.replace("Bambu Lab ", "")))?.id || "a1"), show: true, grid: true };
  const bedSize = () => st.bed === "file" && own ? own : BEDS.find(b => b.id === st.bed) || BEDS[1];
  const fmtT = s => s >= 3600 ? `${Math.floor(s / 3600)} h ${Math.round(s % 3600 / 60)} min` : `${Math.max(1, Math.round(s / 60))} min`;
  const sw = c => `<span class="m3sw" style="background:${/^#[0-9a-f]{6,8}$/i.test(c || "") ? c.slice(0, 7) : "#c8c8c8"}"></span>`;
  const bedOpts = (own ? [`<option value="file">${esc(pr.model || "This file's printer")} · ${m3n(own.w)} × ${m3n(own.d)} mm</option>`] : [])
    .concat(BEDS.map(b => `<option value="${b.id}">${esc(b.name)} · ${b.w} × ${b.d} mm</option>`)).join("");
  const plateRow = (p, i) => {
    const extra = [p.objects?.length ? p.objects.slice(0, 3).join(", ") + (p.objects.length > 3 ? ` and ${p.objects.length - 3} more` : "") : "", p.time ? fmtT(p.time) : "", p.weight ? `${m3n(p.weight)} g` : ""].filter(Boolean).join(" · ");
    return `<button class="m3plate" data-pl="${i}">${p.picture ? `<img src="/_nx_ui/pc/3mf-pic?path=${q(path)}&plate=${p.n}" alt="">` : '<span class="m3pimg"></span>'}<span><b>Plate ${p.n}${p.name ? " · " + esc(p.name) : ""}${(p.filaments || []).map(f => sw(f.color)).join("")}</b><small>${esc(extra || "Nothing on it")}</small></span></button>`;
  };
  const fil = (info.filaments || []).filter(f => f.color || f.type).map(f => `<div class="m3prow">${sw(f.color)}<span>${f.n}. ${esc(f.type || "Filament")}</span><small>${esc(f.name || "")}</small></div>`).join("");
  const sets = (info.settings || []).map(([k, val]) => `<div class="m3kv"><span>${esc(k)}</span><b>${esc(val)}</b></div>`).join("");
  body.innerHTML = `<div class="m3psec"><div class="m3kv"><span>Printer</span><b>${esc(pr.model || pr.preset || "Not saved in the file")}</b></div>${pr.nozzle ? `<div class="m3kv"><span>Nozzle</span><b>${esc(pr.nozzle)}</b></div>` : ""}${info.slicer ? `<div class="m3kv"><span>Made with</span><b>${esc(info.slicer)}</b></div>` : ""}</div>
<label class="m3pl">Show on the bed of<select class="sel2" data-bed>${bedOpts}</select></label>
<div class="m3pnote" data-bednote></div>
<label class="m3chk"><input type="checkbox" data-show checked> Show the bed</label><label class="m3chk"><input type="checkbox" data-grid checked> 1 cm grid</label>
<h4>Plates</h4><div class="m3plates">${plates.length > 1 ? '<button class="m3plate" data-pl="-1"><span class="m3pimg all"></span><span><b>All plates</b><small>' + plates.length + ' plates</small></span></button>' : ""}${plates.map(plateRow).join("")}</div>
${info.sliced ? "" : '<div class="m3pnote">Print time and weight show for sliced files only. Slice and save the project in Bambu Studio or OrcaSlicer to see them here.</div>'}
${fil ? `<h4>Filaments</h4>${fil}` : ""}
<h4>Print settings</h4>${sets || '<div class="m3pnote">This file has no print settings saved in it.</div>'}`;
  const bedSel = $("[data-bed]", body); bedSel.value = st.bed;
  // Bambu Studio puts plate n of a project in a grid: columns side by side, rows going toward -Y, 1/5 of a bed apart.
  const cols = Math.max(1, Math.ceil(Math.sqrt(plates.length || 1)));
  const fileRect = i => own ? { x: own.x + (i % cols) * own.w * 1.2, y: own.y - Math.floor(i / cols) * own.d * 1.2, w: own.w, d: own.d } : null;
  const inside = (b, box) => { const cx = (box.lo[0] + box.hi[0]) / 2, cy = (box.lo[1] + box.hi[1]) / 2; return cx >= b.x && cx <= b.x + b.w && cy >= b.y && cy <= b.y + b.d; };
  const place = (i, box) => {
    // The file's own plate where its objects are on it; another printer's bed, or no plate data: centred under them.
    const fr = fileRect(i), size = bedSize();
    const mid = fr && inside(fr, box) ? [fr.x + fr.w / 2, fr.y + fr.d / 2] : [(box.lo[0] + box.hi[0]) / 2, (box.lo[1] + box.hi[1]) / 2];
    if (st.bed === "file" && fr && inside(fr, box)) return fr;
    return { x: mid[0] - size.w / 2, y: mid[1] - size.d / 2, w: size.w, d: size.d };
  };
  function apply() {
    const one = st.plate >= 0 && plates[st.plate];
    v3.showItems(one && one.items && one.items.length && info.items > 1 ? one.items : null);
    const box = v3.shownBox(), z = Math.abs(box.lo[2]) < 1 ? 0 : box.lo[2];
    let beds = [];
    if (st.show) {
      if (one || plates.length <= 1) beds = [place(Math.max(0, st.plate), box)];
      // All plates: a bed under each plate's own objects.
      else beds = plates.map((p, i) => p.items && p.items.length && info.items > 1 ? place(i, v3.boxOf(p.items)) : fileRect(i)).filter(Boolean);
    }
    v3.setBeds(beds, st.grid, z);
    const size = bedSize(), span = [box.hi[0] - box.lo[0], box.hi[1] - box.lo[1], box.hi[2] - box.lo[2]];
    const big = (one || plates.length <= 1) && (span[0] > size.w + 0.5 || span[1] > size.d + 0.5 || (size.h && span[2] > size.h + 0.5));
    const note = $("[data-bednote]", body);
    note.textContent = big ? `This is bigger than the ${m3n(size.w)} × ${m3n(size.d)}${size.h ? " × " + m3n(size.h) : ""} mm space of this printer.` : st.bed === "file" ? "" : "Only for a look. The file keeps its own printer.";
    note.classList.toggle("warn", !!big); note.hidden = !note.textContent;
    $$(".m3plate", body).forEach(b => b.classList.toggle("on", +b.dataset.pl === st.plate || (plates.length <= 1 && +b.dataset.pl === 0)));
  }
  st.plate = plates.length > 1 ? -1 : 0;
  bedSel.addEventListener("change", () => { st.bed = bedSel.value; apply(); });
  $("[data-show]", body).addEventListener("change", e => { st.show = e.target.checked; apply(); });
  $("[data-grid]", body).addEventListener("change", e => { st.grid = e.target.checked; v3.grid(st.grid); });
  $(".m3plates", body).addEventListener("click", e => { const b = e.target.closest("[data-pl]"); if (!b) return; st.plate = +b.dataset.pl; apply(); });
  apply();
  // Test hook: open the panel on a plate (-1: all) and a bed.
  if (PV.testPrint) { const t = PV.testPrint; PV.testPrint = null; if (typeof t.plate === "number") st.plate = t.plate; if (t.bed) { st.bed = t.bed; bedSel.value = t.bed; } apply(); $('[data-t="print"]', wrap)?.click(); }
}
function parseModel(buf) {
  const d = new DataView(buf), u = o => d.getUint32(o, true), i32 = o => d.getInt32(o, true);
  if (buf.byteLength < 28 || String.fromCharCode(d.getUint8(0), d.getUint8(1), d.getUint8(2), d.getUint8(3)) !== "NXM2") throw new Error("bad");
  const flags = u(4), nt = u(8), nl = u(12), ng = u(16), nlg = u(20), np = u(24);
  let o = 28;
  const groups = [], lineGroups = [], parts = [], td = new TextDecoder("utf-8");
  for (let i = 0; i < ng; i++, o += 16) groups.push({ color: u(o), start: u(o + 4), count: u(o + 8), part: i32(o + 12) });
  for (let i = 0; i < nlg; i++, o += 12) lineGroups.push({ start: u(o), count: u(o + 4), part: i32(o + 8) });
  for (let i = 0; i < np; i++) { const n = u(o + 4); parts.push({ parent: i32(o), name: td.decode(new Uint8Array(buf, o + 8, n)) }); o += 8 + Math.ceil(n / 4) * 4; }
  const tris = new Float32Array(buf, o, nt), lines = new Float32Array(buf, o + nt * 4, nl);
  const box = (a, from, to) => {
    const lo = [Infinity, Infinity, Infinity], hi = [-Infinity, -Infinity, -Infinity];
    for (let i = from; i + 2 < to; i += 3) for (let k = 0; k < 3; k++) { const v = a[i + k]; if (v < lo[k]) lo[k] = v; if (v > hi[k]) hi[k] = v; }
    return [lo, hi];
  };
  // Each group's box, for picking and for a selected part's size.
  for (const g of groups) [g.lo, g.hi] = box(tris, g.start, g.start + g.count);
  const [lo, hi] = box(tris, 0, tris.length), [llo, lhi] = box(lines, 0, lines.length);
  for (let k = 0; k < 3; k++) { lo[k] = Math.min(lo[k], llo[k]); hi[k] = Math.max(hi[k], lhi[k]); }
  if (!isFinite(lo[0])) { lo.fill(0); hi.fill(0); }
  for (const p of parts) if (!(p.parent >= 0 && p.parent < np)) p.parent = -1;
  // Build 66: an OpenSCAD file's parameters, echo lines and error follow the floats.
  let info = null;
  const io = o + (nt + nl) * 4;
  if ((flags & 2) && io + 4 <= buf.byteLength) { const n = u(io); try { info = JSON.parse(td.decode(new Uint8Array(buf, io + 4, Math.min(n, buf.byteLength - io - 4)))); } catch (e) { info = null; } }
  return { info, tris, lines, groups, lineGroups, parts, noEdges: !!(flags & 1), lo, hi, size: [hi[0] - lo[0], hi[1] - lo[1], hi[2] - lo[2]] };
}
function view3d(wrap, cv, gl, m, yUp) {
  const ov = $("canvas.m3ov", wrap), ctx = ov.getContext("2d");
  const sh = (type, src) => { const s = gl.createShader(type); gl.shaderSource(s, src); gl.compileShader(s); return s; };
  const prog = fs => { const p = gl.createProgram(); gl.attachShader(p, sh(gl.VERTEX_SHADER, VS)); gl.attachShader(p, sh(gl.FRAGMENT_SHADER, fs)); gl.bindAttribLocation(p, 0, "p"); gl.linkProgram(p); return p; };
  const VS = "#version 300 es\nin vec3 p;uniform mat4 mv,pr;out vec3 vp;out vec3 wp;void main(){vec4 q=mv*vec4(p,1.0);vp=q.xyz;wp=p;gl_Position=pr*q;}";
  // Flat shading from the surface's own slope, lit from the viewer's side; both sides lit the same. Build 65: the
  // section cut drops everything past the cut, the inside shows darker, and a selected part is tinted yellow.
  const CUT = "if(cutOn==1&&dot(wp,cut.xyz)>cut.w)discard;";
  const FS = "#version 300 es\nprecision highp float;in vec3 vp;in vec3 wp;uniform vec3 col;uniform vec4 tint,cut;uniform int cutOn;out vec4 o;void main(){" + CUT + "vec3 n=normalize(cross(dFdx(vp),dFdy(vp)));vec3 l=normalize(vec3(0.35,0.55,1.0));float d=abs(dot(n,l));float s=pow(abs(n.z),24.0);vec3 c=mix(col,tint.rgb,tint.a);float k=(cutOn==1&&!gl_FrontFacing)?0.55:1.0;o=vec4((c*(0.30+0.62*d)+vec3(0.12*s))*k,1.0);}";
  const LS = "#version 300 es\nprecision highp float;in vec3 vp;in vec3 wp;uniform vec4 col4,cut;uniform int cutOn;out vec4 o;void main(){" + CUT + "o=col4;}";
  const pt = prog(FS), pl = prog(LS);
  const U = (p, n) => gl.getUniformLocation(p, n);
  const buf = a => { const b = gl.createBuffer(); gl.bindBuffer(gl.ARRAY_BUFFER, b); gl.bufferData(gl.ARRAY_BUFFER, a, gl.STATIC_DRAW); return b; };
  const bt = m.tris.length ? buf(m.tris) : null, bl = m.lines.length ? buf(m.lines) : null;
  let bp = null, patchFloats = 0, patchCut = 1, bq = null;
  // Build 70: the printer bed under a 3MF file (outline, then the 1 cm grid, then the plate itself as two triangles).
  let bb = null, bed = null;
  const c = [(m.lo[0] + m.hi[0]) / 2, (m.lo[1] + m.hi[1]) / 2, (m.lo[2] + m.hi[2]) / 2];
  let r = Math.max(1e-6, Math.hypot(m.size[0], m.size[1], m.size[2]) / 2); const fov = 35 * Math.PI / 180;
  const ISO = { az: -Math.PI / 4, el: Math.PI / 6 };
  /* Build 70: the camera keeps its own direction (d, from the middle toward the eye) and up (u), in a frame where
     the third axis is up, so it can turn over the top and bottom like the iPhone's globe (AxisGlobe trackball).
     az/el still name the fixed views. */
  const aeDir = (az, el) => [Math.cos(el) * Math.cos(az), Math.cos(el) * Math.sin(az), Math.sin(el)];
  const aeUp = (az, el) => [-Math.sin(el) * Math.cos(az), -Math.sin(el) * Math.sin(az), Math.cos(el)];
  const cam = { d: aeDir(ISO.az, ISO.el), u: aeUp(ISO.az, ISO.el), dist: 1, px: 0, py: 0 };
  const camAE = () => ({ az: Math.atan2(cam.d[1], cam.d[0]), el: Math.asin(Math.max(-1, Math.min(1, cam.d[2]))) });
  // Turns v around a unit axis by an angle (Rodrigues).
  const turn = (v, a, t) => {
    const co = Math.cos(t), si = Math.sin(t), k = (a[0] * v[0] + a[1] * v[1] + a[2] * v[2]) * (1 - co);
    return [v[0] * co + (a[1] * v[2] - a[2] * v[1]) * si + a[0] * k, v[1] * co + (a[2] * v[0] - a[0] * v[2]) * si + a[1] * k, v[2] * co + (a[0] * v[1] - a[1] * v[0]) * si + a[2] * k];
  };
  const unit = v => { const l = Math.hypot(v[0], v[1], v[2]) || 1; return [v[0] / l, v[1] / l, v[2] / l]; };
  const crs = (a, b) => [a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]];
  const dt3 = (a, b) => a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
  // Keeps d and u at right angles and of length 1 after many small turns.
  const tidy = () => { cam.d = unit(cam.d); const k = dt3(cam.u, cam.d); cam.u = unit([cam.u[0] - cam.d[0] * k, cam.u[1] - cam.d[1] * k, cam.u[2] - cam.d[2] * k]); };
  // The globe: free turning around the camera's own up and right, as on the iPhone (no stop at the top or bottom).
  function trackball(dx, dy, k) {
    const right = unit(crs(cam.u, cam.d));
    cam.d = turn(cam.d, cam.u, -dx * k);
    cam.d = turn(cam.d, right, -dy * k); cam.u = turn(cam.u, right, -dy * k); tidy();
  }
  // The model: turns around the model's up, and tips up or down without passing the top or bottom (as before).
  function turntable(dx, dy, k) {
    const Z = [0, 0, 1];
    cam.d = turn(cam.d, Z, -dx * k); cam.u = turn(cam.u, Z, -dx * k);
    const right = unit(crs(cam.u, cam.d)), nd = turn(cam.d, right, -dy * k), nu = turn(cam.u, right, -dy * k);
    const was = Math.abs(cam.d[2]), now = Math.abs(nd[2]);
    if (now <= Math.sin(1.55) || now < was) { cam.d = nd; cam.u = nu; }
    tidy();
  }
  const rgb = v => v === 0xFFFFFFFF ? [0.60, 0.71, 0.86] : [(v >> 16 & 255) / 255, (v >> 8 & 255) / 255, (v & 255) / 255];
  const fitDist = () => r / Math.sin(fov / 2) * 1.08;
  let raf = 0, live = true, glide = null;

  /* Parts: which are hidden (with everything under them) and which is selected (with everything under it). */
  const np = m.parts.length, hidden = new Set();
  let sel = -1, off = new Uint8Array(np), inSel = new Uint8Array(np);
  const under = (set, p) => { for (let k = 0; p >= 0 && k < 256; p = m.parts[p].parent, k++) if (set(p)) return true; return false; };
  function partsChanged() {
    off = new Uint8Array(np); inSel = new Uint8Array(np);
    for (let p = 0; p < np; p++) { off[p] = under(x => hidden.has(x), p) ? 1 : 0; inSel[p] = sel >= 0 && under(x => x === sel, p) ? 1 : 0; }
    renderTree(); showSel(); showCutLabel(); draw();
  }
  const shown = part => part < 0 || !off[part];

  /* The camera. */
  function mats(W, H) {
    // From the up-is-third frame to the model's own (y up for some files).
    const M = v => yUp ? [v[0], v[2], -v[1]] : v;
    const o = M(cam.d), eye = [c[0] + o[0] * cam.dist, c[1] + o[1] * cam.dist, c[2] + o[2] * cam.dist];
    const mv = lookAt(eye, c, M(cam.u)); mv[12] += cam.px; mv[13] += cam.py;
    const near = Math.max(cam.dist - r * 1.6, r * 0.002), pr = persp(fov, W / H, near, cam.dist + r * 1.6);
    return { mv, pr, W, H };
  }
  let cur = null;
  // Where a point lands on the canvas, in CSS pixels, with the clip w (null behind the camera).
  function project(p, k = cur) {
    const v = k.mv, x = v[0] * p[0] + v[4] * p[1] + v[8] * p[2] + v[12], y = v[1] * p[0] + v[5] * p[1] + v[9] * p[2] + v[13], z = v[2] * p[0] + v[6] * p[1] + v[10] * p[2] + v[14];
    const P = k.pr, cx = P[0] * x + P[8] * z, cy = P[5] * y + P[9] * z, cw = -z;
    if (!(cw > 1e-6)) return null;
    return [(cx / cw + 1) / 2 * k.W, (1 - cy / cw) / 2 * k.H, cw];
  }
  // The ray under a pointer, in model millimetres.
  function ray(x, y) {
    const k = cur, v = k.mv, t = Math.tan(fov / 2), asp = k.W / k.H;
    const dv = [((x / k.W) * 2 - 1) * t * asp, (1 - (y / k.H) * 2) * t, -1];
    // The camera turns and moves the model; turning back is the transposed turn.
    const tx = [v[12], v[13], v[14]];
    const back = w => [v[0] * w[0] + v[1] * w[1] + v[2] * w[2], v[4] * w[0] + v[5] * w[1] + v[6] * w[2], v[8] * w[0] + v[9] * w[1] + v[10] * w[2]];
    const o = back([-tx[0], -tx[1], -tx[2]]), d = MM.norm(back(dv));
    return { o, d };
  }

  /* Section cut: X, Y or Z, at a position from the slider (0..1 over the model, a little past each side). */
  // Build 68: the cut goes through all parts, or only the selected part (with the parts under it) while the rest
  // stays whole. The cut faces are filled in solid (see caps in frame()), and holes inside them stay open.
  const cutState = { axis: -1, t: 0.5, only: false };
  const cutPos = () => { const a = cutState.axis, half = (m.hi[a] - m.lo[a]) / 2 * 1.04; return c[a] + (cutState.t * 2 - 1) * Math.max(half, 1e-6); };
  const cutsPart = part => cutState.axis >= 0 && (!cutState.only || (part >= 0 && !!inSel[part]));
  const isCut = (p, part) => cutsPart(part) && p[cutState.axis] > cutPos();

  /* Picking: the nearest triangle under the pointer among the parts on show, not past the cut. */
  function pick(x, y) {
    if (!cur) return null;
    const { o, d } = ray(x, y), T = m.tris;
    let best = null;
    const inv = [1 / d[0], 1 / d[1], 1 / d[2]];
    for (const g of m.groups) {
      if (!shown(g.part) || !isFinite(g.lo[0])) continue;
      let t0 = 0, t1 = Infinity;
      for (let k = 0; k < 3; k++) {
        let a = (g.lo[k] - o[k]) * inv[k], b = (g.hi[k] - o[k]) * inv[k];
        if (a > b) [a, b] = [b, a];
        t0 = Math.max(t0, a); t1 = Math.min(t1, b);
      }
      if (t0 > t1 * (1 + 1e-6) + 1e-6 || (best && t0 > best.t)) continue;
      for (let i = g.start; i + 8 < g.start + g.count; i += 9) {
        const e1x = T[i + 3] - T[i], e1y = T[i + 4] - T[i + 1], e1z = T[i + 5] - T[i + 2];
        const e2x = T[i + 6] - T[i], e2y = T[i + 7] - T[i + 1], e2z = T[i + 8] - T[i + 2];
        const px = d[1] * e2z - d[2] * e2y, py = d[2] * e2x - d[0] * e2z, pz = d[0] * e2y - d[1] * e2x;
        const det = e1x * px + e1y * py + e1z * pz;
        if (Math.abs(det) < 1e-12) continue;
        const id = 1 / det, sx = o[0] - T[i], sy = o[1] - T[i + 1], sz = o[2] - T[i + 2];
        const uu = (sx * px + sy * py + sz * pz) * id; if (uu < 0 || uu > 1) continue;
        const qx = sy * e1z - sz * e1y, qy = sz * e1x - sx * e1z, qz = sx * e1y - sy * e1x;
        const vv = (d[0] * qx + d[1] * qy + d[2] * qz) * id; if (vv < 0 || uu + vv > 1) continue;
        const t = (e2x * qx + e2y * qy + e2z * qz) * id;
        if (t <= 0 || (best && t >= best.t)) continue;
        const p = [o[0] + d[0] * t, o[1] + d[1] * t, o[2] + d[2] * t];
        if (isCut(p, g.part)) continue;
        const n = MM.norm([e1y * e2z - e1z * e2y, e1z * e2x - e1x * e2z, e1x * e2y - e1y * e2x]);
        best = { t, point: p, index: i / 9, group: g, part: g.part, normal: MM.dot(n, d) > 0 ? MM.mul(n, -1) : n };
      }
    }
    // Build 68: a filled cut face in front of the nearest surface. A point on the cut is inside the part when a ray
    // from it crosses the part's surface an odd number of times (holes and inner spaces cross it evenly).
    const a = cutState.axis;
    if (a >= 0 && Math.abs(d[a]) > 1e-9) {
      const tp = (cutPos() - o[a]) / d[a];
      if (tp > 0 && (!best || tp < best.t)) {
        const q = [o[0] + d[0] * tp, o[1] + d[1] * tp, o[2] + d[2] * tp];
        for (const [part, gs] of capParts()) {
          if (!gs.some(g => isFinite(g.lo[0]) && q.every((v, k) => k === a || (v >= g.lo[k] - 1e-6 && v <= g.hi[k] + 1e-6)))) continue;
          if (!insidePart(gs, q, d)) continue;
          const n = [0, 0, 0]; n[a] = d[a] > 0 ? -1 : 1;
          best = { t: tp, point: q, cap: true, part, group: gs[0], normal: n };
          break;
        }
      }
    }
    return best;
  }
  // The parts being cut, each with its groups (the groups without a part together).
  function capParts() {
    const map = new Map();
    for (const g of m.groups) if (shown(g.part) && cutsPart(g.part)) { if (!map.has(g.part)) map.set(g.part, []); map.get(g.part).push(g); }
    return map;
  }
  function insidePart(gs, q, d) {
    const T = m.tris; let odd = 0;
    for (const g of gs) for (let i = g.start; i + 8 < g.start + g.count; i += 9) {
      const e1x = T[i + 3] - T[i], e1y = T[i + 4] - T[i + 1], e1z = T[i + 5] - T[i + 2];
      const e2x = T[i + 6] - T[i], e2y = T[i + 7] - T[i + 1], e2z = T[i + 8] - T[i + 2];
      const px = d[1] * e2z - d[2] * e2y, py = d[2] * e2x - d[0] * e2z, pz = d[0] * e2y - d[1] * e2x;
      const det = e1x * px + e1y * py + e1z * pz; if (Math.abs(det) < 1e-12) continue;
      const id = 1 / det, sx = q[0] - T[i], sy = q[1] - T[i + 1], sz = q[2] - T[i + 2];
      const uu = (sx * px + sy * py + sz * pz) * id; if (uu < 0 || uu > 1) continue;
      const qx = sy * e1z - sz * e1y, qy = sz * e1x - sx * e1z, qz = sx * e1y - sy * e1x;
      const vv = (d[0] * qx + d[1] * qy + d[2] * qz) * id; if (vv < 0 || uu + vv > 1) continue;
      if ((e2x * qx + e2y * qy + e2z * qz) * id > 0) odd ^= 1;
    }
    return odd === 1;
  }
  // Build 68: where the cut crosses a part's surface, as lines joined end to end (for a circle on a cut face).
  function cutLoops(gs) {
    const a = cutState.axis, w = cutPos(), T = m.tris, eps = r * 1e-6, key = p => p.map(v => Math.round(v / eps)).join(",");
    const segs = [];
    for (const g of gs) for (let i = g.start; i + 8 < g.start + g.count; i += 9) {
      const pts = [];
      for (let k = 0; k < 3; k++) {
        const P = [T[i + k * 3], T[i + k * 3 + 1], T[i + k * 3 + 2]], Q = [T[i + (k + 1) % 3 * 3], T[i + (k + 1) % 3 * 3 + 1], T[i + (k + 1) % 3 * 3 + 2]];
        const dp = P[a] - w, dq = Q[a] - w;
        if ((dp < 0) !== (dq < 0)) { const f = dp / (dp - dq); pts.push([P[0] + (Q[0] - P[0]) * f, P[1] + (Q[1] - P[1]) * f, P[2] + (Q[2] - P[2]) * f]); }
      }
      if (pts.length === 2) segs.push(pts);
    }
    const ends = new Map(), used = new Uint8Array(segs.length);
    segs.forEach((sg, i) => { for (const e of [0, 1]) { const k = key(sg[e]); if (!ends.has(k)) ends.set(k, []); ends.get(k).push(i); } });
    const loops = [];
    for (let i = 0; i < segs.length; i++) {
      if (used[i]) continue; used[i] = 1;
      const pts = [segs[i][0], segs[i][1]];
      for (let guard = 0; guard < segs.length; guard++) {
        const next = (ends.get(key(pts[pts.length - 1])) || []).find(j => !used[j]); if (next === undefined) break;
        used[next] = 1; const sg = segs[next]; pts.push(key(sg[0]) === key(pts[pts.length - 1]) ? sg[1] : sg[0]);
      }
      loops.push(pts);
    }
    return loops;
  }
  // Whether a point on the model can be seen from the camera (nothing in front of it, not past the cut).
  function canSee(p, part) {
    if (isCut(p, part) || !cur) return false;
    const s = project(p); if (!s) return false;
    const h = pick(s[0], s[1]); if (!h) return true;
    const eye = ray(s[0], s[1]).o, d = MM.dist(eye, p);
    return h.t >= d - Math.max(d * 0.002, r * 0.002);
  }

  /* Measuring meshes: welded per part on first use (the parts without a part id together). */
  const meshes = new Map();
  function meshOf(part) {
    if (meshes.has(part)) return meshes.get(part);
    const gs = m.groups.filter(g => g.part === part), total = gs.reduce((s, g) => s + g.count, 0), raw = new Float32Array(total), starts = new Map();
    let at = 0; for (const g of gs) { starts.set(g, at / 9); raw.set(m.tris.subarray(g.start, g.start + g.count), at); at += g.count; }
    const one = { mesh: new MM.Mesh(raw), starts };
    meshes.set(part, one);
    return one;
  }
  const visibleParts = () => { const s = new Set(); for (const g of m.groups) if (shown(g.part)) s.add(g.part); return [...s]; };

  /* Measure state, as in the iPhone app's CADInspector. */
  const MODES = ["Point", "Face", "Circle", "Edge"];
  const HINT = ["Click two points on the model", "Click two flat faces", "Click a round edge or the wall of a hole", "Click an edge of the model"];
  const ms = { on: false, mode: 0, first: null, busy: 0 };
  let marks = { dots: [], lines: [], paths: [] };
  const statEl = $(".m3stat", wrap), measEl = $(".m3meas", wrap), selEl = $(".m3sel", wrap);
  const say = t => { statEl.textContent = t; };
  function clearMarks() { marks = { dots: [], lines: [], paths: [] }; setPatch(null); draw(); }
  function setPatch(floats) {
    if (bp) { gl.deleteBuffer(bp); bp = null; }
    patchFloats = 0;
    if (floats && floats.length) { bp = buf(floats); patchFloats = floats.length; }
  }
  function setMode(i) {
    ms.mode = i; ms.first = null; clearMarks();
    $$(".m3modes button[data-mode]", wrap).forEach(b => b.classList.toggle("on", +b.dataset.mode === i));
    say(HINT[i]);
  }
  function setMeasure(on) {
    ms.on = on; ms.first = null; ms.busy++;
    wrap.classList.toggle("measuring", on); $('[data-t="measure"]', wrap).classList.toggle("on", on);
    measEl.hidden = !on;
    if (on) setMode(ms.mode); else clearMarks();
    showSel();
  }
  const ring = (ci, n = 72) => {
    const w = ci.axis, h = Math.abs(w[0]) < 0.9 ? [1, 0, 0] : [0, 1, 0], u = MM.norm(MM.cross(w, h)), v = MM.cross(w, u), pts = [];
    for (let i = 0; i < n; i++) { const a = i / n * Math.PI * 2; pts.push(MM.add(ci.center, MM.add(MM.mul(u, Math.cos(a) * ci.radius), MM.mul(v, Math.sin(a) * ci.radius)))); }
    return pts;
  };
  function measureClick(x, y) {
    const hit = pick(x, y), mode = ms.mode;
    if (mode === 0) {
      if (!hit) { ms.first = null; clearMarks(); say(HINT[0]); return; }
      if (!ms.first) { clearMarks(); marks.dots.push(hit.point); ms.first = hit.point; say("Click the second point"); }
      else { marks.dots.push(hit.point); marks.lines.push([ms.first, hit.point]); say(MM.pointText(ms.first, hit.point)); ms.first = null; }
      draw(); sfx("btn"); return;
    }
    if (mode === 1 && !hit) { ms.first = null; clearMarks(); say(HINT[1]); return; }
    // Welding a big part takes a moment: say so first, then work.
    const token = ++ms.busy;
    say(mode === 1 ? "Finding the face…" : mode === 2 ? "Finding the circle…" : "Finding the edge…");
    setTimeout(() => { if (token === ms.busy && live) { try { find(hit, x, y, mode); } catch (e) { say("This model can't be measured here."); } } }, 30);
  }
  function find(hit, x, y, mode) {
    // Build 68: a filled cut face is flat, and a hole through it is a circle on the cut.
    if (mode === 1 && hit.cap) {
      const face = { point: hit.point, normal: hit.normal };
      if (!ms.first) clearMarks();
      marks.dots.push(hit.point);
      if (ms.first) { marks.lines.push([ms.first.point, hit.point]); say(MM.faceText(ms.first, face)); ms.first = null; sfx("btn"); }
      else { ms.first = { ...face, patch: [] }; say("Click the second flat face"); }
      draw(); return;
    }
    if (mode === 2 && hit && hit.cap) {
      const axis = [0, 0, 0]; axis[cutState.axis] = 1;
      const loops = cutLoops(capParts().get(hit.part) || []).filter(l => l.length >= 6)
        .map(l => ({ l, d: Math.min(...l.map(p => MM.dist(p, hit.point))) })).sort((a, b) => a.d - b.d);
      for (const { l } of loops.slice(0, 6)) { const ci = MM.fitCircle(l, axis); if (ci) { showCircle(ci); return; } }
    }
    if (mode === 1) {
      const { mesh, starts } = meshOf(hit.part), start = mesh.clicked(starts.get(hit.group) + (hit.index - hit.group.start / 9), hit.point);
      const flat = mesh.flatFace(start);
      if (!flat) { say("That isn't a flat face\n" + HINT[1]); return; }
      const normal = MM.dot(flat.normal, hit.normal) < 0 ? MM.mul(flat.normal, -1) : flat.normal;
      const face = { point: hit.point, normal };
      if (!ms.first) clearMarks();
      const lift = MM.mul(normal, r * 0.0015), pf = [];
      for (const i of flat.triangles.slice(0, 20000)) for (const p of mesh.corners(i)) pf.push(p[0] + lift[0], p[1] + lift[1], p[2] + lift[2]);
      // Both faces stay lit: the new patch is added to the first one.
      const old = ms.first && ms.first.patch ? ms.first.patch : [];
      const all = new Float32Array(old.length + pf.length); all.set(old); all.set(pf, old.length); setPatch(all);
      patchCut = cutsPart(hit.part) && (!ms.first || ms.first.part === undefined || cutsPart(ms.first.part)) ? 1 : 0;
      marks.dots.push(hit.point);
      if (ms.first) { marks.lines.push([ms.first.point, hit.point]); say(MM.faceText(ms.first, face)); ms.first = null; sfx("btn"); }
      else { ms.first = { ...face, patch: pf, part: hit.part }; say("Click the second flat face"); }
      draw(); return;
    }
    // Circle: a round wall under the pointer first. Then Circle and Edge: the edge nearest the pointer on screen.
    if (mode === 2 && hit && !hit.cap) {
      const { mesh, starts } = meshOf(hit.part), start = mesh.clicked(starts.get(hit.group) + (hit.index - hit.group.start / 9), hit.point);
      const wall = mesh.circleAround(start);
      if (wall) { showCircle(wall); return; }
    }
    let nearest = null;
    const cands = [];
    for (const part of visibleParts()) { const { mesh } = meshOf(part); for (const e of MM.screenEdges(mesh, project, [x, y])) cands.push({ mesh, e, part }); }
    cands.sort((a, b) => a.e.distance - b.e.distance);
    for (const cd of cands.slice(0, 16)) if (canSee(cd.e.point, cd.part)) { nearest = cd; break; }
    if (!nearest || nearest.e.distance > 14) {
      if (!hit) { ms.first = null; clearMarks(); say(HINT[mode]); return; }
      say(MM.missText(mode === 2, nearest ? MM.dist(hit.point, nearest.e.point) : null)); return;
    }
    const res = nearest.mesh.pickEdge(nearest.e.u, nearest.e.v);
    if (mode === 3 && res.straight) showEdge(res.straight);
    else if (mode === 3 && res.round) showRoundEdge(res.round);
    else if (mode === 2 && res.round) showCircle(res.round.circle);
    else say(mode === 2 ? "That edge isn't round\nClick a round edge or the wall of a hole" : "No edge under the pointer\nClick the model on or right next to an edge");
  }
  function showCircle(ci) {
    if (ms.first && ms.first.circle) {
      const a = ms.first.circle; ms.first = null;
      marks.paths.push({ pts: ring(ci), closed: true }); marks.dots.push(ci.center); marks.lines.push([a.center, ci.center]);
      say(MM.twoCirclesText(a, ci));
    } else {
      clearMarks(); ms.first = { circle: ci };
      marks.paths.push({ pts: ring(ci), closed: true }); marks.dots.push(ci.center);
      say(MM.circleText(ci) + "\nClick another circle for the distance between centres");
    }
    draw(); sfx("btn");
  }
  function showEdge(e) {
    if (ms.first && ms.first.edge) {
      const a = ms.first.edge; ms.first = null;
      const link = MM.edgeLink(a, e);
      marks.lines.push([e.start, e.end, 1], [link.from, link.to]); marks.dots.push(link.from, link.to);
      say(MM.edgeText(a, e));
    } else { clearMarks(); ms.first = { edge: e }; marks.lines.push([e.start, e.end, 1]); say("Click the second edge"); }
    draw(); sfx("btn");
  }
  // A round edge stands on its own: lit along its whole length, with its size.
  function showRoundEdge(e) {
    clearMarks(); ms.first = null;
    marks.paths.push({ pts: e.points, closed: e.closed, thick: true }); marks.dots.push(e.circle.center);
    say(MM.roundEdgeText(e) + "\nA round edge is measured on its own");
    draw(); sfx("btn");
  }

  /* A selected part: tinted yellow, with its name and size. */
  function showSel() {
    if (sel < 0 || ms.on) { selEl.hidden = true; return; }
    const lo = [Infinity, Infinity, Infinity], hi = [-Infinity, -Infinity, -Infinity];
    for (const g of m.groups) if (g.part >= 0 && inSel[g.part] && isFinite(g.lo[0])) for (let k = 0; k < 3; k++) { lo[k] = Math.min(lo[k], g.lo[k]); hi[k] = Math.max(hi[k], g.hi[k]); }
    const size = isFinite(lo[0]) ? `\nX ${m3n(hi[0] - lo[0])} · Y ${m3n(hi[1] - lo[1])} · Z ${m3n(hi[2] - lo[2])} mm` : "";
    selEl.textContent = m.parts[sel].name + size; selEl.hidden = false;
  }
  function select(p) { sel = p; partsChanged(); const row = $(`.m3row[data-i="${p}"]`, wrap); if (row) row.scrollIntoView({ block: "nearest" }); }

  /* The parts list. */
  const tree = $(".m3tree", wrap);
  const depth = p => { let d = 0; for (let k = 0; m.parts[p].parent >= 0 && k < 64; p = m.parts[p].parent, k++) d++; return d; };
  function renderTree() {
    if (!tree) return;
    if (!tree.childElementCount && np) {
      // In tree order: each part followed by the parts under it.
      const kids = Array.from({ length: np }, () => []), roots = [];
      m.parts.forEach((p, i) => (p.parent >= 0 ? kids[p.parent] : roots).push(i));
      const order = [], walk = i => { order.push(i); kids[i].forEach(walk); };
      roots.forEach(walk);
      tree.innerHTML = order.map(i => `<div class="m3row" data-i="${i}" style="padding-left:${10 + Math.min(depth(i), 8) * 16}px">${esc(m.parts[i].name || "Part " + (i + 1))}</div>`).join("");
    }
    $$(".m3row", tree).forEach(el => { const i = +el.dataset.i; el.classList.toggle("sel", i === sel); el.classList.toggle("hid", !!off[i]); });
    $$("[data-p]", wrap).forEach(b => { if (b.dataset.p !== "all") b.disabled = sel < 0; });
    $('[data-t="parts"]', wrap)?.classList.toggle("on", !$(".m3parts", wrap).hidden);
  }
  tree?.addEventListener("click", e => { const row = e.target.closest(".m3row"); if (row) select(+row.dataset.i === sel ? -1 : +row.dataset.i); });
  $(".m3pa", wrap)?.addEventListener("click", e => {
    const a = e.target.closest("[data-p]")?.dataset.p; if (!a) return;
    if (a === "hide" && sel >= 0) { hidden.add(sel); sel = -1; }
    else if (a === "iso" && sel >= 0) {
      // Everything that is neither the selected part, under it, nor above it goes out of view.
      hidden.clear();
      const above = new Set(); for (let p = m.parts[sel].parent, k = 0; p >= 0 && k < 256; p = m.parts[p].parent, k++) above.add(p);
      for (let p = 0; p < np; p++) if (p !== sel && !above.has(p) && !under(x => x === sel, p)) hidden.add(p);
    } else if (a === "all") hidden.clear();
    ms.first = null; if (ms.on) { clearMarks(); say(HINT[ms.mode]); }
    partsChanged();
  });

  /* Toolbar, menus and the cut slider. */
  const menus = $$(".m3menu", wrap), cutCard = $(".m3cut", wrap), slider = $(".m3cut input", wrap), cutLabel = $(".m3cutl", wrap);
  const closeMenus = () => { const any = menus.some(x => !x.hidden); menus.forEach(x => x.hidden = true); return any; };
  $(".m3tools", wrap).addEventListener("click", e => {
    const b = e.target.closest("[data-t]"); if (!b) return;
    const t = b.dataset.t;
    if (t === "measure") { closeMenus(); setMeasure(!ms.on); return; }
    if (t === "parts") { closeMenus(); const p = $(".m3parts", wrap); p.hidden = !p.hidden; if (!p.hidden) printPanel(false); renderTree(); return; }
    if (t === "print") { closeMenus(); const pp = $(".m3print", wrap); if (pp) printPanel(pp.hidden); return; }
    const mm = menus.find(x => x.dataset.m === t); if (!mm) return;
    const was = !mm.hidden;
    closeMenus(); mm.hidden = was;
    if (!was) mm.style.top = (b.offsetParent.offsetTop + b.offsetTop) + "px";
  });
  // Build 70: the Print panel of a 3MF file sits where the Parts panel does, so one closes the other.
  function printPanel(on) {
    const pp = $(".m3print", wrap); if (!pp) return;
    pp.hidden = !on; $('[data-t="print"]', wrap)?.classList.toggle("on", on);
    if (on) { const p = $(".m3parts", wrap); if (p && !p.hidden) { p.hidden = true; renderTree(); } }
  }
  function setCut(axis) {
    cutState.axis = axis; if (axis >= 0) { cutState.t = 0.5; slider.value = 500; }
    cutCard.hidden = axis < 0; $('[data-t="cut"]', wrap).classList.toggle("on", axis >= 0);
    showCutLabel(); ms.first = null; if (ms.on) { clearMarks(); say(HINT[ms.mode]); } draw();
  }
  const showCutLabel = () => {
    $$("[data-who]", wrap).forEach(b => b.classList.toggle("on", +b.dataset.who === (cutState.only ? 1 : 0)));
    if (cutState.axis < 0) return;
    const at = `Cut ${"XYZ"[cutState.axis]} ${cutPos().toFixed(1)} mm`;
    cutLabel.textContent = !cutState.only ? at : sel < 0 ? "Select a part to cut it" : `${at} · ${m.parts[sel].name || "Part " + (sel + 1)}`;
    cutLabel.title = cutLabel.textContent;
  };
  wrap.addEventListener("click", e => {
    const b = e.target.closest("[data-cut]"); if (b) { closeMenus(); setCut(+b.dataset.cut); return; }
    const w = e.target.closest("[data-who]");
    if (w) { cutState.only = w.dataset.who === "1"; ms.first = null; if (ms.on) { clearMarks(); say(HINT[ms.mode]); } showCutLabel(); draw(); sfx("sel"); }
  });
  slider.addEventListener("input", () => { cutState.t = slider.value / 1000; showCutLabel(); draw(); });
  $('[data-m="views"]', wrap).addEventListener("click", e => { const v = e.target.closest("[data-v]")?.dataset.v; if (v) { closeMenus(); view(v); } });
  $(".m3modes", wrap).addEventListener("click", e => { const b = e.target.closest("[data-mode]"); if (b) setMode(+b.dataset.mode); });

  /* Camera views, with a short glide to the new view (the view also fits the model). */
  const EL = Math.PI / 2 - 0.001;
  const VIEWS = { iso: ISO, top: { az: -Math.PI / 2, el: EL }, bottom: { az: -Math.PI / 2, el: -EL }, front: { az: -Math.PI / 2, el: 0 }, back: { az: Math.PI / 2, el: 0 }, right: { az: 0, el: 0 }, left: { az: Math.PI, el: 0 } };
  function view(name) {
    const to = VIEWS[name]; if (!to) return;
    glideTo(to.az, to.el);
  }
  // A short glide to a direction: the eye swings along the shortest way and the up settles to the view's up.
  function glideTo(az, el) {
    const td = aeDir(az, el), tu = aeUp(az, el);
    let ax = crs(cam.d, td); const sn = Math.hypot(ax[0], ax[1], ax[2]), ang = Math.atan2(sn, dt3(cam.d, td));
    ax = sn > 1e-9 ? ax.map(v => v / sn) : cam.u.slice();
    glide = { t0: performance.now(), from: { d: cam.d.slice(), u: cam.u.slice(), dist: cam.dist, px: cam.px, py: cam.py }, to: { d: td, u: tu, dist: fitDist(), px: 0, py: 0 }, ax, ang };
    draw();
  }
  const fit = () => { glide = null; cam.dist = fitDist(); cam.px = cam.py = 0; draw(); };

  function draw() { if (live && !raf) raf = requestAnimationFrame(frame); }
  function frame() {
    raf = 0; if (!live) return;
    if (glide) {
      const k = Math.min(1, (performance.now() - glide.t0) / 380), e = 1 - Math.pow(1 - k, 3);
      for (const key of ["dist", "px", "py"]) cam[key] = glide.from[key] + (glide.to[key] - glide.from[key]) * e;
      const g = glide; cam.d = turn(g.from.d, g.ax, g.ang * e);
      const ru = turn(g.from.u, g.ax, g.ang * e); cam.u = [0, 1, 2].map(i => ru[i] * (1 - e) + g.to.u[i] * e);
      if (Math.hypot(...cam.u) < 1e-6) cam.u = g.to.u.slice();
      tidy();
      if (k >= 1) { glide = null; cam.d = g.to.d.slice(); cam.u = g.to.u.slice(); } else draw();
    }
    const dpr = window.devicePixelRatio || 1, W = Math.max(1, cv.clientWidth), H = Math.max(1, cv.clientHeight), w = Math.round(W * dpr), h = Math.round(H * dpr);
    if (cv.width !== w || cv.height !== h) { cv.width = w; cv.height = h; }
    if (ov.width !== w || ov.height !== h) { ov.width = w; ov.height = h; }
    gl.viewport(0, 0, w, h); gl.clearColor(0, 0, 0, 0); gl.clear(gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT); gl.enable(gl.DEPTH_TEST); gl.depthFunc(gl.LESS);
    // The camera turns around the model's middle, with Z up (3D printing and CAD) or Y up (OBJ).
    cur = mats(W, H);
    const cutOn = cutState.axis >= 0 ? 1 : 0, cutV = [cutState.axis === 0 ? 1 : 0, cutState.axis === 1 ? 1 : 0, cutState.axis === 2 ? 1 : 0, cutOn ? cutPos() : 0];
    const setup = p => { gl.useProgram(p); gl.uniformMatrix4fv(U(p, "mv"), false, cur.mv); gl.uniformMatrix4fv(U(p, "pr"), false, cur.pr); gl.uniform4fv(U(p, "cut"), cutV); gl.uniform1i(U(p, "cutOn"), cutOn); };
    gl.enableVertexAttribArray(0);
    if (bt) {
      setup(pt);
      gl.enable(gl.POLYGON_OFFSET_FILL); gl.polygonOffset(1, 1);
      gl.bindBuffer(gl.ARRAY_BUFFER, bt); gl.vertexAttribPointer(0, 3, gl.FLOAT, false, 0, 0);
      const cu = U(pt, "col"), tu = U(pt, "tint"), ou = U(pt, "cutOn"), tintOf = part => part >= 0 && inSel[part] ? [1, 0.80, 0.0, 0.45] : [0, 0, 0, 0];
      for (const g of m.groups) {
        if (!shown(g.part)) continue;
        gl.uniform3fv(cu, rgb(g.color)); gl.uniform4fv(tu, tintOf(g.part)); gl.uniform1i(ou, cutsPart(g.part) ? 1 : 0);
        gl.drawArrays(gl.TRIANGLES, g.start / 3, g.count / 3);
      }
      gl.disable(gl.POLYGON_OFFSET_FILL);
      // Build 68: the cut faces, filled. For each part being cut, the stencil counts how many of its surfaces lie in
      // front of each pixel of the cut (an odd count is inside the part), then a flat face on the cut fills those
      // pixels. Holes and inner spaces count even and stay open.
      if (cutOn) {
        const a = cutState.axis, w = cutPos(), quads = [];
        const caps = [...capParts()].map(([part, gs]) => {
          const lo = [Infinity, Infinity, Infinity], hi = [-Infinity, -Infinity, -Infinity];
          for (const g of gs) if (isFinite(g.lo[0])) for (let k = 0; k < 3; k++) { lo[k] = Math.min(lo[k], g.lo[k]); hi[k] = Math.max(hi[k], g.hi[k]); }
          if (!(w > lo[a] && w < hi[a])) return null;
          const u = (a + 1) % 3, v = (a + 2) % 3, pad = r * 0.01, P = (x, y) => { const q = [0, 0, 0]; q[a] = w; q[u] = x; q[v] = y; return q; };
          const c0 = P(lo[u] - pad, lo[v] - pad), c1 = P(hi[u] + pad, lo[v] - pad), c2 = P(hi[u] + pad, hi[v] + pad), c3 = P(lo[u] - pad, hi[v] + pad);
          quads.push(...c0, ...c1, ...c2, ...c0, ...c2, ...c3);
          return { part, gs, at: quads.length / 3 - 6 };
        }).filter(Boolean);
        if (caps.length) {
          if (!bq) bq = gl.createBuffer();
          gl.bindBuffer(gl.ARRAY_BUFFER, bq); gl.bufferData(gl.ARRAY_BUFFER, new Float32Array(quads), gl.DYNAMIC_DRAW);
          gl.enable(gl.STENCIL_TEST); gl.clearStencil(0);
          for (const cp of caps) {
            gl.stencilMask(0xff); gl.clear(gl.STENCIL_BUFFER_BIT);
            // Count: every surface of the part on this side of the cut flips the lowest stencil bit.
            gl.colorMask(false, false, false, false); gl.depthMask(false); gl.disable(gl.DEPTH_TEST);
            gl.stencilFunc(gl.ALWAYS, 0, 0xff); gl.stencilOp(gl.KEEP, gl.KEEP, gl.INVERT); gl.stencilMask(1);
            gl.bindBuffer(gl.ARRAY_BUFFER, bt); gl.vertexAttribPointer(0, 3, gl.FLOAT, false, 0, 0); gl.uniform1i(ou, 1);
            for (const g of cp.gs) gl.drawArrays(gl.TRIANGLES, g.start / 3, g.count / 3);
            // Fill: the flat face on the cut where the count is odd, in the part's colour.
            gl.colorMask(true, true, true, true); gl.depthMask(true); gl.enable(gl.DEPTH_TEST);
            gl.stencilFunc(gl.EQUAL, 1, 1); gl.stencilOp(gl.KEEP, gl.KEEP, gl.KEEP); gl.stencilMask(0);
            gl.bindBuffer(gl.ARRAY_BUFFER, bq); gl.vertexAttribPointer(0, 3, gl.FLOAT, false, 0, 0); gl.uniform1i(ou, 0);
            gl.uniform3fv(cu, rgb(cp.gs[0].color).map(v => v * 0.86)); gl.uniform4fv(tu, tintOf(cp.part));
            gl.drawArrays(gl.TRIANGLES, cp.at, 6);
          }
          gl.stencilMask(0xff); gl.disable(gl.STENCIL_TEST);
        }
      }
    }
    if (bl) {
      setup(pl); gl.uniform4fv(U(pl, "col4"), [0.13, 0.17, 0.24, 1]);
      gl.bindBuffer(gl.ARRAY_BUFFER, bl); gl.vertexAttribPointer(0, 3, gl.FLOAT, false, 0, 0);
      const lo = U(pl, "cutOn");
      for (const g of m.lineGroups) if (shown(g.part)) { gl.uniform1i(lo, cutsPart(g.part) ? 1 : 0); gl.drawArrays(gl.LINES, g.start / 3, g.count / 3); }
    }
    if (bb && bed) {
      // The bed: a see-through plate, its edge, and the 1 cm grid when it is on. The section cut leaves it alone.
      setup(pl); gl.uniform1i(U(pl, "cutOn"), 0);
      gl.bindBuffer(gl.ARRAY_BUFFER, bb); gl.vertexAttribPointer(0, 3, gl.FLOAT, false, 0, 0);
      gl.enable(gl.BLEND); gl.blendFunc(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA); gl.depthMask(false); gl.depthFunc(gl.LEQUAL);
      gl.uniform4fv(U(pl, "col4"), [0.42, 0.52, 0.66, 0.10]); gl.drawArrays(gl.TRIANGLES, bed.fill[0], bed.fill[1]);
      if (bed.grid && bed.lines[1]) { gl.uniform4fv(U(pl, "col4"), [0.30, 0.40, 0.56, 0.30]); gl.drawArrays(gl.LINES, bed.lines[0], bed.lines[1]); }
      gl.uniform4fv(U(pl, "col4"), [0.0, 0.40, 0.86, 0.85]); gl.drawArrays(gl.LINES, bed.edge[0], bed.edge[1]);
      gl.disable(gl.BLEND); gl.depthMask(true); gl.depthFunc(gl.LESS);
    }
    if (bp) {
      // A measured face: a see-through orange layer over it.
      setup(pl); gl.uniform4fv(U(pl, "col4"), [1, 0.58, 0, 0.38]); gl.uniform1i(U(pl, "cutOn"), cutOn && patchCut ? 1 : 0);
      gl.enable(gl.BLEND); gl.blendFunc(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA); gl.depthMask(false); gl.depthFunc(gl.LEQUAL);
      gl.bindBuffer(gl.ARRAY_BUFFER, bp); gl.vertexAttribPointer(0, 3, gl.FLOAT, false, 0, 0); gl.drawArrays(gl.TRIANGLES, 0, patchFloats / 3);
      gl.disable(gl.BLEND); gl.depthMask(true); gl.depthFunc(gl.LESS);
    }
    // Marks on top: orange lines, rings and dots, the same size at any zoom.
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0); ctx.clearRect(0, 0, W, H);
    ctx.lineCap = ctx.lineJoin = "round"; ctx.strokeStyle = "#ff9500";
    const path = (pts, closed, width) => {
      ctx.lineWidth = width; ctx.beginPath(); let pen = false;
      for (const p of closed ? [...pts, pts[0]] : pts) { const s = project(p); if (!s) { pen = false; continue; } if (pen) ctx.lineTo(s[0], s[1]); else { ctx.moveTo(s[0], s[1]); pen = true; } }
      ctx.stroke();
    };
    for (const l of marks.lines) path([l[0], l[1]], false, l[2] ? 4 : 2.5);
    for (const p of marks.paths) path(p.pts, p.closed, p.thick ? 4 : 2.5);
    for (const p of marks.dots) { const s = project(p); if (!s) continue; ctx.beginPath(); ctx.arc(s[0], s[1], 5, 0, Math.PI * 2); ctx.fillStyle = "#ff9500"; ctx.fill(); ctx.lineWidth = 2; ctx.strokeStyle = "#fff"; ctx.stroke(); ctx.strokeStyle = "#ff9500"; }
    drawGlobe();
  }

  /* Build 67: the X/Y/Z globe in the corner, as on the iPhone: a see-through ball with the axes inside that turns
     with the model. Dragging it turns the model; clicking an axis cap looks along that axis. */
  const gc = $("canvas.m3globe", wrap), gx = gc && gc.getContext("2d");
  const GAX = [["X", [1, 0, 0], "#ff3b30"], ["Y", [0, 1, 0], "#34c759"], ["Z", [0, 0, 1], "#007aff"]];
  let gcaps = [];
  // A model direction as it shows in the globe: right, up, and toward you.
  const gdir = d => { const v = cur.mv; return [v[0] * d[0] + v[4] * d[1] + v[8] * d[2], v[1] * d[0] + v[5] * d[1] + v[9] * d[2], v[2] * d[0] + v[6] * d[1] + v[10] * d[2]]; };
  function drawGlobe() {
    if (!gx || !cur) return;
    const dpr = window.devicePixelRatio || 1, S = gc.clientWidth || 96, px = Math.round(S * dpr);
    if (gc.width !== px || gc.height !== px) { gc.width = gc.height = px; }
    gx.setTransform(dpr, 0, 0, dpr, 0, 0); gx.clearRect(0, 0, S, S);
    // The iPhone's globe: a ball of radius 1.08 seen with an orthographic scale of 1.35.
    const k = S / 2 / 1.35, o = S / 2, at = q => [o + q[0] * k, o - q[1] * k];
    gx.beginPath(); gx.arc(o, o, 1.08 * k, 0, Math.PI * 2); gx.fillStyle = "rgba(142,142,147,.16)"; gx.fill();
    gx.lineWidth = 1.6; gx.strokeStyle = "rgba(60,60,67,.42)"; gx.stroke();
    // Three lines of latitude and longitude that turn with the model.
    gx.lineWidth = 0.9; gx.strokeStyle = "rgba(60,60,67,.22)";
    for (const [a, b] of [[0, 1], [0, 2], [1, 2]]) {
      gx.beginPath();
      for (let i = 0; i <= 48; i++) { const t = i / 48 * Math.PI * 2, d = [0, 0, 0]; d[a] = Math.cos(t) * 1.08; d[b] = Math.sin(t) * 1.08; const q = at(gdir(d)); if (i) gx.lineTo(q[0], q[1]); else gx.moveTo(q[0], q[1]); }
      gx.stroke();
    }
    // Sticks and caps, the far ones first.
    const parts = [];
    for (const [name, dir, col] of GAX) {
      const p = gdir(dir), n = gdir(dir.map(v => -v * 0.85));
      parts.push({ z: p[2] * 0.375, f: () => { const a = at([0, 0]), b = at(p.map(v => v * 0.75)); gx.lineWidth = 0.09 * k; gx.lineCap = "round"; gx.strokeStyle = col; gx.beginPath(); gx.moveTo(a[0], a[1]); gx.lineTo(b[0], b[1]); gx.stroke(); } });
      parts.push({ z: p[2], cap: { name: "+" + name, dir, q: at(p), r: 0.24 * k }, f: () => { const q = at(p); gx.beginPath(); gx.arc(q[0], q[1], 0.24 * k, 0, Math.PI * 2); gx.fillStyle = col; gx.fill(); gx.fillStyle = "#fff"; gx.font = `700 ${Math.round(0.26 * k)}px Inter,sans-serif`; gx.textAlign = "center"; gx.textBaseline = "middle"; gx.fillText(name, q[0], q[1] + 0.5); } });
      parts.push({ z: n[2], cap: { name: "-" + name, dir: dir.map(v => -v), q: at(n), r: 0.14 * k }, f: () => { const q = at(n); gx.globalAlpha = 0.45; gx.beginPath(); gx.arc(q[0], q[1], 0.14 * k, 0, Math.PI * 2); gx.fillStyle = col; gx.fill(); gx.globalAlpha = 1; } });
    }
    parts.push({ z: 0, f: () => { gx.beginPath(); gx.arc(o, o, 0.12 * k, 0, Math.PI * 2); gx.fillStyle = "rgba(60,60,67,.6)"; gx.fill(); } });
    parts.sort((a, b) => a.z - b.z).forEach(x => x.f());
    gcaps = parts.filter(x => x.cap).sort((a, b) => b.z - a.z).map(x => x.cap);
  }
  // Looks along a model direction (from that side toward the middle), fitting the model.
  function lookAlong(d) {
    const h = yUp ? d[1] : d[2], flat = yUp ? [d[0], -d[2]] : [d[0], d[1]];
    let el = Math.asin(Math.max(-1, Math.min(1, h))), az = Math.atan2(flat[1], flat[0]);
    if (Math.abs(h) > 0.99) { el = Math.sign(h) * (Math.PI / 2 - 0.001); az = -Math.PI / 2; }
    glideTo(az, el);
  }
  if (gc) {
    let gd = null;
    gc.addEventListener("pointerdown", e => { if (e.button !== 0) return; e.preventDefault(); e.stopPropagation(); gc.setPointerCapture(e.pointerId); closeMenus(); glide = null; gd = { x: e.clientX, y: e.clientY, x0: e.clientX, y0: e.clientY, far: false }; });
    gc.addEventListener("pointermove", e => {
      if (!gd) return; const dx = e.clientX - gd.x, dy = e.clientY - gd.y; gd.x = e.clientX; gd.y = e.clientY;
      if (!gd.far && Math.hypot(e.clientX - gd.x0, e.clientY - gd.y0) < 3) return;
      gd.far = true; gc.classList.add("grabbing");
      // As on the iPhone: 0.02 radians for each point dragged, turning freely over the top and bottom.
      trackball(dx, dy, 0.02); draw();
    });
    const gup = e => {
      const d = gd; gd = null; gc.classList.remove("grabbing");
      if (!d || d.far || e.type !== "pointerup") return;
      const b = gc.getBoundingClientRect(), x = e.clientX - b.left, y = e.clientY - b.top;
      const hit = gcaps.find(c => Math.hypot(x - c.q[0], y - c.q[1]) <= c.r + 3);
      if (hit) { sfx("btn"); lookAlong(hit.dir); }
    };
    gc.addEventListener("pointerup", gup); gc.addEventListener("pointercancel", gup);
    gc.addEventListener("wheel", e => { e.preventDefault(); glide = null; cam.dist = Math.max(r * 0.02, Math.min(r * 60, cam.dist * (e.deltaY < 0 ? 1 / 1.12 : 1.12))); draw(); }, { passive: false });
  }

  /* Pointer: drag turns or moves; a click (no drag) measures or selects a part. */
  let drag = null;
  const down = e => {
    if (e.button !== 0 && e.button !== 1 && e.button !== 2) return;
    e.preventDefault(); cv.setPointerCapture(e.pointerId); closeMenus();
    drag = { x: e.clientX, y: e.clientY, x0: e.clientX, y0: e.clientY, move: e.button !== 0 || e.shiftKey, left: e.button === 0 && !e.shiftKey, far: false };
    glide = null;
  };
  const move = e => {
    if (!drag) return; const dx = e.clientX - drag.x, dy = e.clientY - drag.y; drag.x = e.clientX; drag.y = e.clientY;
    if (!drag.far && Math.hypot(e.clientX - drag.x0, e.clientY - drag.y0) < 4) return;
    drag.far = true; cv.classList.add("grabbing");
    if (drag.move) { const k = 2 * cam.dist * Math.tan(fov / 2) / Math.max(1, cv.clientHeight); cam.px += dx * k; cam.py -= dy * k; }
    else turntable(dx, dy, 0.008);
    draw();
  };
  const up = e => {
    const d = drag; drag = null; cv.classList.remove("grabbing");
    if (!d || d.far || !d.left || e.type !== "pointerup") return;
    const b = cv.getBoundingClientRect(), x = e.clientX - b.left, y = e.clientY - b.top;
    if (ms.on) { measureClick(x, y); return; }
    if (!np) return;
    const hit = pick(x, y);
    select(hit && hit.part >= 0 ? hit.part : -1);
  };
  const wheel = e => { e.preventDefault(); glide = null; cam.dist = Math.max(r * 0.02, Math.min(r * 60, cam.dist * (e.deltaY < 0 ? 1 / 1.12 : 1.12))); draw(); };
  cv.addEventListener("pointerdown", down); cv.addEventListener("pointermove", move); cv.addEventListener("pointerup", up); cv.addEventListener("pointercancel", up);
  cv.addEventListener("wheel", wheel, { passive: false }); cv.addEventListener("dblclick", () => { if (!ms.on) fit(); });
  cv.addEventListener("contextmenu", e => e.preventDefault());
  const ro = new ResizeObserver(draw); ro.observe(cv);
  partsChanged(); fit();
  if (PV.testCut) {
    const tc = PV.testCut; PV.testCut = null;
    if (tc.part >= 0 && tc.part < np) { sel = tc.part; cutState.only = true; partsChanged(); }
    setCut(Math.max(0, Math.min(2, tc.axis | 0)));
    if (typeof tc.t === "number") { cutState.t = Math.max(0, Math.min(1, tc.t)); slider.value = Math.round(cutState.t * 1000); showCutLabel(); }
    if (typeof tc.az === "number" || typeof tc.el === "number") {
      const a0 = camAE(), az = typeof tc.az === "number" ? tc.az : a0.az, el = typeof tc.el === "number" ? tc.el : a0.el;
      cam.d = aeDir(az, el); cam.u = aeUp(az, el);
    }
    draw();
  }
  return {
    fit,
    // Build 66: an OpenSCAD model drawn again keeps the camera.
    camera(v) {
      if (v) {
        glide = null;
        if (Array.isArray(v.d) && Array.isArray(v.u)) { cam.d = v.d.slice(); cam.u = v.u.slice(); tidy(); }
        else if (typeof v.az === "number" && typeof v.el === "number") { cam.d = aeDir(v.az, v.el); cam.u = aeUp(v.az, v.el); }
        for (const key of ["dist", "px", "py"]) if (typeof v[key] === "number") cam[key] = v[key];
        draw();
      }
      return { ...camAE(), d: cam.d.slice(), u: cam.u.slice(), dist: cam.dist, px: cam.px, py: cam.py };
    },
    /* Build 70: the Print panel. showItems shows only the given build items (top parts, in file order; null: all).
       setBeds draws beds ({x, y, w, d} in mm, at the bottom of what shows) and frames them with what shows. */
    showItems(list) {
      if (!np) return;
      const tops = []; for (let p = 0; p < np; p++) if (m.parts[p].parent < 0) tops.push(p);
      hidden.clear(); if (list) { const keep = new Set(list.map(i => tops[i]).filter(p => p !== undefined)); for (const p of tops) if (!keep.has(p)) hidden.add(p); }
      partsChanged();
    },
    boxOf(list) {
      const tops = []; for (let p = 0; p < np; p++) if (m.parts[p].parent < 0) tops.push(p);
      const keep = new Set(list.map(i => tops[i])), top = p => { for (let k = 0; p >= 0 && m.parts[p].parent >= 0 && k < 256; k++) p = m.parts[p].parent; return p; };
      const lo = [Infinity, Infinity, Infinity], hi = [-Infinity, -Infinity, -Infinity];
      for (const g of m.groups) if ((g.part < 0 || keep.has(top(g.part))) && isFinite(g.lo[0])) for (let k = 0; k < 3; k++) { lo[k] = Math.min(lo[k], g.lo[k]); hi[k] = Math.max(hi[k], g.hi[k]); }
      return isFinite(lo[0]) ? { lo, hi } : { lo: m.lo.slice(), hi: m.hi.slice() };
    },
    shownBox() {
      const lo = [Infinity, Infinity, Infinity], hi = [-Infinity, -Infinity, -Infinity];
      for (const g of m.groups) if (shown(g.part) && isFinite(g.lo[0])) for (let k = 0; k < 3; k++) { lo[k] = Math.min(lo[k], g.lo[k]); hi[k] = Math.max(hi[k], g.hi[k]); }
      return isFinite(lo[0]) ? { lo, hi } : { lo: m.lo.slice(), hi: m.hi.slice() };
    },
    setBeds(beds, grid, z) {
      const edge = [], lines = [], fill = [];
      for (const b of beds || []) {
        const x0 = b.x, y0 = b.y, x1 = b.x + b.w, y1 = b.y + b.d;
        edge.push(x0, y0, z, x1, y0, z, x1, y0, z, x1, y1, z, x1, y1, z, x0, y1, z, x0, y1, z, x0, y0, z);
        for (let x = Math.ceil(x0 / 10 + 1e-6) * 10; x < x1 - 1e-6; x += 10) lines.push(x, y0, z, x, y1, z);
        for (let y = Math.ceil(y0 / 10 + 1e-6) * 10; y < y1 - 1e-6; y += 10) lines.push(x0, y, z, x1, y, z);
        fill.push(x0, y0, z, x1, y0, z, x1, y1, z, x0, y0, z, x1, y1, z, x0, y1, z);
      }
      if (bb) { gl.deleteBuffer(bb); bb = null; } bed = null;
      if (edge.length) {
        bb = buf(new Float32Array([...fill, ...edge, ...lines]));
        bed = { grid: !!grid, fill: [0, fill.length / 3], edge: [fill.length / 3, edge.length / 3], lines: [(fill.length + edge.length) / 3, lines.length / 3] };
      }
      // Frame what shows together with the beds.
      const bx = this.shownBox(), lo = bx.lo, hi = bx.hi;
      for (const b of beds || []) { lo[0] = Math.min(lo[0], b.x); lo[1] = Math.min(lo[1], b.y); hi[0] = Math.max(hi[0], b.x + b.w); hi[1] = Math.max(hi[1], b.y + b.d); lo[2] = Math.min(lo[2], z); }
      for (let k = 0; k < 3; k++) c[k] = (lo[k] + hi[k]) / 2;
      r = Math.max(1e-6, Math.hypot(hi[0] - lo[0], hi[1] - lo[1], hi[2] - lo[2]) / 2);
      fit();
    },
    grid(on) { if (bed) { bed.grid = !!on; draw(); } },
    // Build 70 test hook: a globe drag of dx, dy points (free turning, like the iPhone).
    globeDrag(dx, dy) { glide = null; trackball(dx, dy, 0.02); draw(); return { ...camAE(), d: cam.d.slice(), u: cam.u.slice() }; },
    // Esc steps back one thing at a time: a menu, the measurement, measuring, the selection. False: close the viewer.
    esc() {
      if (closeMenus()) return true;
      if (ms.on && (ms.first || marks.dots.length || marks.lines.length || marks.paths.length || bp)) { ms.first = null; clearMarks(); say(HINT[ms.mode]); return true; }
      if (ms.on) { setMeasure(false); return true; }
      if (sel >= 0) { select(-1); return true; }
      return false;
    },
    stop() { live = false; ms.busy++; ro.disconnect(); if (raf) cancelAnimationFrame(raf); [bt, bl, bp, bq, bb].forEach(b => b && gl.deleteBuffer(b)); const x = gl.getExtension("WEBGL_lose_context"); if (x) x.loseContext(); }
  };
}
/* Build 66: OpenSCAD (.scad) files. The engine's nx-cad draws them with a port of the iPhone app's reader and
   sends the Customizer's parameters, the echo lines and any error with the model. The window keeps the
   Customizer's values; every change draws the model again with them. Presets live beside the file in
   OpenSCAD's own format (name.json), and Save values writes the values into the .scad file itself. */
Object.assign(M3_ICON, {
  custom: '<path d="M4 6h9M17 6h3M4 12h3M11 12h9M4 18h11M19 18h1"/><circle cx="15" cy="6" r="2"/><circle cx="9" cy="12" r="2"/><circle cx="17" cy="18" r="2"/>',
  code: '<path d="M8 7l-5 5 5 5M16 7l5 5-5 5"/>',
  console: '<rect x="3" y="4" width="18" height="16" rx="2.5"/><path d="M7 9l3 3-3 3M12 15h5"/>',
  export: '<path d="M12 3v11M7 9l5 5 5-5"/><path d="M4 16v3a2 2 0 002 2h12a2 2 0 002-2v-3"/>'
});
const scadSame = (a, b) => JSON.stringify(a) === JSON.stringify(b);
// A preset's value as the parameter's own kind (OpenSCAD writes presets as text), as the iPhone's SCADPresetStore.coerce.
function scadCoerce(v, p) {
  const d = p.default;
  if (typeof v !== "string") return v;
  const s = v.trim();
  if (typeof d === "number") { const n = Number(s); return s !== "" && isFinite(n) ? n : v; }
  if (typeof d === "boolean") { const l = s.toLowerCase(); return l === "true" ? true : l === "false" ? false : v; }
  if (Array.isArray(d) && s.startsWith("[") && s.endsWith("]")) {
    const n = s.slice(1, -1).split(",").map(x => x.trim()).filter(x => x !== "").map(Number).filter(x => isFinite(x));
    return n.length ? n : v;
  }
  return v;
}
async function showScad(path, it, my) {
  const S = { path, it, my, values: {}, params: [], sig: "", console: [], error: "", stamp: "", sets: {}, preset: "", ro: !!it.arc, first: true, open: null, code: null, ab: null, t: 0, v3: null, wrap: null, busy: "" };
  S.ui = scadPanels(S);
  PV.g3 = {
    stop() { S.dead = true; clearTimeout(S.t); if (S.ab) S.ab.abort(); if (S.v3) S.v3.stop(); S.v3 = null; },
    fit() { if (S.v3) S.v3.fit(); },
    esc() {
      if (S.v3 && S.v3.esc()) return true;
      if (!S.ui.code.hidden) { scadOpen(S, "code", false); return true; }
      if (!S.ui.panel.hidden) { scadOpen(S, "custom", false); return true; }
      return false;
    }
  };
  pvMsg("Drawing the OpenSCAD model…");
  await scadDraw(S);
  if (!S.ro && !S.dead) scadLoadPresets(S);
}
// Draws the model with the current values. The first time fills the viewer; later, the new model takes the old
// one's place with the same camera, and the panels stay as they are.
async function scadDraw(S) {
  clearTimeout(S.t);
  if (S.ab) S.ab.abort();
  const ab = S.ab = new AbortController();
  if (!S.first) scadBusy(S, "Drawing…");
  let buf;
  try { buf = await (await api(`/_nx_ui/pc/model?path=${q(S.path)}&set=${q(JSON.stringify(S.values))}`, { raw: true, signal: ab.signal })).arrayBuffer(); }
  catch (e) {
    if (S.dead || ab !== S.ab || e.name === "AbortError") return;
    if (S.first) { PV.g3 = null; pvMsg(why(e)); } else { scadBusy(S, ""); fail(e); }
    return;
  }
  if (S.dead || ab !== S.ab || S.my !== PV.seq) return;
  let m;
  try { m = parseModel(buf); } catch (e) { if (S.first) { PV.g3 = null; problem(e, "viewer"); pvMsg("The model couldn't be read."); } else { scadBusy(S, ""); fail(e, "", "The model couldn't be read."); } return; }
  const info = m.info || {};
  S.params = Array.isArray(info.params) ? info.params : [];
  S.console = Array.isArray(info.console) ? info.console : [];
  S.error = info.error || "";
  if (info.stamp) S.stamp = info.stamp;
  // Values for parameters the file no longer has are dropped.
  const names = new Set(S.params.map(p => p.name));
  for (const k of Object.keys(S.values)) if (!names.has(k)) delete S.values[k];
  const has3d = m.tris.length > 0;
  // The Customizer, code and console stay in place (a slider keeps its drag); only the 3D part is swapped.
  if (!S.wrap) {
    S.wrap = document.createElement("div"); S.wrap.className = "m3wrap scad";
    for (const k of ["panel", "code", "cards", "busy"]) S.wrap.appendChild(S.ui[k]);
  }
  const stage = document.createElement("div"); stage.className = "m3wrap m3stage";
  stage.innerHTML = has3d ? m3html(m.parts.length > 0, true) : `<div class="m3tools">${scadButtons(false)}</div>`;
  let gl = null;
  if (has3d) {
    gl = $("canvas.m3gl", stage).getContext("webgl2", { antialias: true, alpha: true, premultipliedAlpha: true, stencil: true });
    if (!gl) { PV.g3 = null; pvMsg("This PC's graphics can't show 3D here. Use Open with Windows."); return; }
  }
  const cam = S.v3 && S.v3.camera ? S.v3.camera() : null;
  if (S.v3) { S.v3.stop(); S.v3 = null; }
  if (S.stage) S.stage.replaceWith(stage); else S.wrap.prepend(stage);
  S.stage = stage;
  if (!pvBody.contains(S.wrap)) { pvBody.className = "vbody pv3dstage"; pvBody.innerHTML = ""; pvBody.appendChild(S.wrap); }
  if (has3d) {
    S.v3 = view3d(stage, $("canvas.m3gl", stage), gl, m, false);
    if (cam) S.v3.camera(cam);
    const s = m.size;
    pv3dSize.textContent = `${m3n(s[0])} × ${m3n(s[1])} × ${m3n(s[2])} mm · ${m.tris.length / 9 >= 1000 ? Math.round(m.tris.length / 9000) + "k" : m.tris.length / 9} triangles` + (m.noEdges ? " · edges hidden (very detailed)" : "");
    pv3d.hidden = false;
  } else pv3d.hidden = true;
  $(".m3tools", stage).addEventListener("click", e => {
    const b = e.target.closest("[data-t]"); if (!b) return;
    const t = b.dataset.t;
    if (t === "custom" || t === "code") scadOpen(S, t, S.ui[t === "custom" ? "panel" : "code"].hidden);
    else if (t === "console") { S.showCon = !S.showCon; scadCards(S); }
    else if (t === "parts" && !$(".m3parts", stage).hidden) scadOpen(S, "custom", false);
  });
  const ex = $('[data-m="export"]', stage);
  if (ex) ex.addEventListener("click", e => { const f = e.target.closest("[data-x]")?.dataset.x; if (f) { ex.hidden = true; scadExport(S, f); } });
  // The panels: the Customizer opens by itself the first time when the file has parameters.
  const sig = JSON.stringify(S.params.map(p => [p.name, p.group, p.caption, p.control, p.default]));
  if (sig !== S.sig) { S.sig = sig; scadFill(S); } else scadSync(S);
  if (S.first) { S.first = false; scadOpen(S, "custom", S.params.length > 0); } else scadOpen(S, null);
  if (S.code && !S.ui.code.hidden) scadShowCode(S);
  scadCards(S); scadBusy(S, S.busy === "Drawing…" ? "" : S.busy);
}
function scadButtons(has3d) {
  return m3btn("custom", "Customizer") + m3btn("code", "Code") + m3btn("console", "Console") + (has3d ? m3btn("export", "Export") : "");
}
function scadPanels(S) {
  const panel = document.createElement("div"); panel.className = "m3scad"; panel.hidden = true;
  panel.innerHTML = `<div class="m3sh"><b>Customizer</b><button class="ib" data-s="close" aria-label="Close the Customizer">×</button></div>
<div class="m3pre"><select aria-label="Preset"></select><button class="btn gray sm" data-s="del">Delete</button></div>
<div class="m3pf"></div>
<div class="m3sa"><div class="m3psave"><input type="text" placeholder="Preset name" aria-label="Preset name" maxlength="80"><button class="btn gray sm" data-s="keep">Save preset</button></div>
<button class="btn gray sm" data-s="reset">Reset to the file's values</button><button class="btn green sm" data-s="write">Save values to the .scad file</button><p class="m3ro" hidden>Open this file from a folder to save presets, values or exports.</p></div>`;
  const code = document.createElement("div"); code.className = "m3code"; code.hidden = true;
  code.innerHTML = '<div class="m3sh"><b>Code</b><button class="ib" data-s="close" aria-label="Close the code">×</button></div><pre class="m3src"></pre>';
  const cards = document.createElement("div"); cards.className = "m3scards";
  cards.innerHTML = '<div class="m3card m3err" hidden></div><div class="m3card m3con" hidden><div class="m3sh"><b>Console</b><button class="ib" data-s="close" aria-label="Close the console">×</button></div><pre></pre></div>';
  const busy = document.createElement("div"); busy.className = "m3busy"; busy.hidden = true;
  panel.addEventListener("keydown", e => { if (e.key !== "Escape") e.stopPropagation(); });
  panel.addEventListener("click", e => {
    const s = e.target.closest("[data-s]")?.dataset.s; if (!s) return;
    if (s === "close") scadOpen(S, "custom", false);
    else if (s === "reset") { S.values = {}; S.preset = ""; scadSync(S); scadLater(S, 0); }
    else if (s === "write") scadWrite(S);
    else if (s === "keep") scadKeepPreset(S);
    else if (s === "del") scadDeletePreset(S);
  });
  $("select", panel).addEventListener("change", e => scadUsePreset(S, e.target.value));
  $(".m3psave input", panel).addEventListener("keydown", e => { if (e.key === "Enter") scadKeepPreset(S); });
  code.addEventListener("click", e => { if (e.target.closest('[data-s="close"]')) scadOpen(S, "code", false); });
  cards.addEventListener("click", e => { if (e.target.closest('[data-s="close"]')) { S.showCon = false; scadCards(S); } });
  return { panel, code, cards, busy };
}
// Opens or closes the Customizer or the code; with no name, only brings the buttons up to date.
function scadOpen(S, which, on) {
  if (which === "custom") { S.ui.panel.hidden = !on; if (on && S.wrap) { const p = $(".m3parts", S.wrap); if (p) p.hidden = true; } }
  if (which === "code") { S.ui.code.hidden = !on; if (on) scadShowCode(S); }
  if (!S.wrap) return;
  S.wrap.classList.toggle("custom-on", !S.ui.panel.hidden);
  $('[data-t="custom"]', S.wrap)?.classList.toggle("on", !S.ui.panel.hidden);
  $('[data-t="code"]', S.wrap)?.classList.toggle("on", !S.ui.code.hidden);
  $('[data-t="console"]', S.wrap)?.classList.toggle("on", !!S.showCon);
  const pb = $('[data-t="parts"]', S.wrap), pp = $(".m3parts", S.wrap);
  if (pb && pp) pb.classList.toggle("on", !pp.hidden);
}
async function scadShowCode(S) {
  const pre = $(".m3src", S.ui.code);
  if (S.code === null) {
    pre.textContent = "Loading…";
    try { S.code = await (await api(fileUrl(S.path), { raw: true })).text(); } catch (e) { pre.textContent = why(e); return; }
  }
  // The line an error names is marked.
  const bad = /line (\d+)/.exec(S.error || ""), n = bad ? +bad[1] : 0;
  pre.innerHTML = "";
  S.code.split(/\r?\n/).forEach((line, i) => {
    const row = document.createElement("div"); row.className = "m3ln" + (i + 1 === n ? " bad" : "");
    const no = document.createElement("i"); no.textContent = i + 1;
    const tx = document.createElement("span"); tx.textContent = line || " ";
    row.append(no, tx); pre.appendChild(row);
  });
  if (n) { const r = pre.children[n - 1]; if (r) r.scrollIntoView({ block: "center" }); }
}
function scadCards(S) {
  const err = $(".m3err", S.ui.cards), con = $(".m3con", S.ui.cards);
  err.hidden = !S.error; err.textContent = S.error;
  con.hidden = !S.showCon;
  $("pre", con).textContent = S.console.length ? S.console.join("\n") : "Nothing was printed. echo() lines show here.";
  if (S.wrap) $('[data-t="console"]', S.wrap)?.classList.toggle("on", !!S.showCon);
}
function scadBusy(S, text) { S.busy = text; S.ui.busy.hidden = !text; S.ui.busy.textContent = text; }
function scadLater(S, ms = 450) { clearTimeout(S.t); S.t = setTimeout(() => scadDraw(S), ms); }
const scadValue = (S, p) => (p.name in S.values ? S.values[p.name] : p.default);
function scadSet(S, p, v) {
  if (scadSame(v, p.default)) delete S.values[p.name]; else S.values[p.name] = v;
  S.preset = ""; $("select", S.ui.panel).value = "";
  scadLater(S);
}
// Builds the Customizer's controls, in the file's groups, as on the iPhone.
function scadFill(S) {
  const box = $(".m3pf", S.ui.panel); box.innerHTML = "";
  if (!S.params.length) { box.innerHTML = '<p class="m3none">This file has no Customizer parameters. Values set at the top of the file, like <code>width = 40;</code>, show here.</p>'; scadPresetsUI(S); scadSync(S); return; }
  let group = null;
  for (const p of S.params) {
    if (p.group && p.group !== group) { const h = document.createElement("h4"); h.textContent = p.group; box.appendChild(h); }
    group = p.group;
    const row = document.createElement("div"); row.className = "m3prm"; row.dataset.n = p.name;
    const lab = document.createElement("label"); lab.textContent = p.name.replace(/_/g, " ");
    row.appendChild(lab);
    if (p.caption) { const c = document.createElement("small"); c.textContent = p.caption; row.appendChild(c); }
    row.appendChild(scadControl(S, p));
    box.appendChild(row);
  }
  scadPresetsUI(S); scadSync(S);
}
function scadControl(S, p) {
  const c = p.control || { kind: "text" }, wrap = document.createElement("div"); wrap.className = "m3ctl";
  const num = (v, step) => { const i = document.createElement("input"); i.type = "number"; i.step = step || "any"; i.value = v; return i; };
  if (c.kind === "toggle") {
    const i = document.createElement("input"); i.type = "checkbox"; i.dataset.k = "toggle";
    i.addEventListener("change", () => scadSet(S, p, i.checked));
    wrap.appendChild(i);
  } else if (c.kind === "slider") {
    const r = document.createElement("input"); r.type = "range"; r.min = c.min; r.max = c.max; r.step = c.step > 0 ? c.step : "any"; r.dataset.k = "range";
    const n = num(scadValue(S, p), c.step > 0 ? c.step : "any"); n.dataset.k = "num";
    r.addEventListener("input", () => { n.value = r.value; scadSet(S, p, +r.value); });
    n.addEventListener("change", () => { const v = Number(n.value); if (n.value !== "" && isFinite(v)) { r.value = v; scadSet(S, p, v); } });
    wrap.append(r, n);
  } else if (c.kind === "number") {
    const n = num(scadValue(S, p)); n.dataset.k = "num";
    n.addEventListener("change", () => { const v = Number(n.value); if (n.value !== "" && isFinite(v)) scadSet(S, p, v); });
    wrap.appendChild(n);
  } else if (c.kind === "options") {
    const s = document.createElement("select"); s.dataset.k = "opt";
    (c.options || []).forEach((o, i) => { const e = document.createElement("option"); e.value = i; e.textContent = o.label || String(o.value); s.appendChild(e); });
    s.addEventListener("change", () => { const o = c.options[+s.value]; if (o) scadSet(S, p, o.value); });
    wrap.appendChild(s);
  } else if (c.kind === "vector") {
    const k = c.count || (Array.isArray(p.default) ? p.default.length : 0);
    for (let i = 0; i < k; i++) {
      const n = num(0); n.dataset.k = "vec"; n.dataset.i = i;
      n.addEventListener("change", () => {
        const all = $$("input[data-k=vec]", wrap).map(x => Number(x.value));
        if (all.every(v => isFinite(v))) scadSet(S, p, all);
      });
      wrap.appendChild(n);
    }
    wrap.classList.add("vec");
  } else {
    const t = document.createElement("input"); t.type = "text"; t.dataset.k = "text";
    t.addEventListener("change", () => scadSet(S, p, t.value));
    wrap.appendChild(t);
  }
  return wrap;
}
// Puts the current values into the controls.
function scadSync(S) {
  for (const p of S.params) {
    const row = $(`.m3prm[data-n="${CSS.escape(p.name)}"]`, S.ui.panel); if (!row) continue;
    const v = scadValue(S, p), c = p.control || {};
    row.classList.toggle("changed", p.name in S.values);
    const el = k => $(`[data-k="${k}"]`, row);
    if (c.kind === "toggle") el("toggle").checked = !!v;
    else if (c.kind === "slider") { el("range").value = v; if (document.activeElement !== el("num")) el("num").value = v; }
    else if (c.kind === "number") { if (document.activeElement !== el("num")) el("num").value = v; }
    else if (c.kind === "options") { const i = (c.options || []).findIndex(o => scadSame(o.value, v)); el("opt").value = i >= 0 ? i : 0; }
    else if (c.kind === "vector") $$("input[data-k=vec]", row).forEach((x, i) => { if (document.activeElement !== x) x.value = Array.isArray(v) && v[i] !== undefined ? v[i] : 0; });
    else { const t = el("text"); if (t && document.activeElement !== t) t.value = typeof v === "string" ? v : JSON.stringify(v); }
  }
  const any = Object.keys(S.values).length > 0;
  $('[data-s="reset"]', S.ui.panel).disabled = !any;
  $('[data-s="write"]', S.ui.panel).disabled = !any || S.ro;
}
function scadPresetsUI(S) {
  const sel = $("select", S.ui.panel), names = Object.keys(S.sets).sort((a, b) => a.localeCompare(b));
  sel.innerHTML = "";
  const first = document.createElement("option"); first.value = ""; first.textContent = names.length ? "The file's own values" : "No presets yet"; sel.appendChild(first);
  for (const n of names) { const o = document.createElement("option"); o.value = n; o.textContent = n; sel.appendChild(o); }
  sel.value = S.sets[S.preset] ? S.preset : "";
  $('[data-s="del"]', S.ui.panel).disabled = !S.preset || S.ro;
  for (const x of $$(".m3psave, [data-s=write]", S.ui.panel)) x.hidden = S.ro;
  $(".m3ro", S.ui.panel).hidden = !S.ro;
}
async function scadLoadPresets(S) {
  try { const r = await api("/_nx_ui/pc/scad/presets", { method: "POST", json: { path: S.path } }); S.sets = r.sets || {}; }
  catch (e) { S.sets = {}; if (e.status === 422) toast("warn", e.message); }
  if (!S.dead) scadPresetsUI(S);
}
function scadUsePreset(S, name) {
  S.preset = name; S.values = {};
  const set = S.sets[name];
  if (set) for (const p of S.params) if (p.name in set) { const v = scadCoerce(set[p.name], p); if (!scadSame(v, p.default)) S.values[p.name] = v; }
  scadPresetsUI(S); scadSync(S); scadLater(S, 0);
}
async function scadSaveSets(S, sets, ok) {
  try { const r = await api("/_nx_ui/pc/scad/presets-save", { method: "POST", json: { path: S.path, sets } }); S.sets = r.sets || {}; toast("ok", ok); return true; }
  catch (e) { fail(e); return false; }
}
async function scadKeepPreset(S) {
  const inp = $(".m3psave input", S.ui.panel), name = inp.value.trim();
  if (!name) { inp.focus(); toast("warn", "Type a name for the preset."); return; }
  const snap = {}; for (const p of S.params) snap[p.name] = scadValue(S, p);
  const sets = Object.assign({}, S.sets, { [name]: snap });
  if (await scadSaveSets(S, sets, `Preset "${name}" saved beside ${S.it.name}`)) { S.preset = name; inp.value = ""; scadPresetsUI(S); }
}
async function scadDeletePreset(S) {
  const name = S.preset; if (!name || !S.sets[name]) return;
  const sets = Object.assign({}, S.sets); delete sets[name];
  if (await scadSaveSets(S, sets, `Preset "${name}" deleted`)) { S.preset = ""; scadPresetsUI(S); }
}
// Writes the changed values into the .scad file, as the iPhone's Save values. A file changed by another program
// since it was opened isn't overwritten.
async function scadWrite(S) {
  if (!Object.keys(S.values).length || S.ro) return;
  scadBusy(S, "Saving…");
  try {
    const r = await api("/_nx_ui/pc/scad/save", { method: "POST", json: { path: S.path, set: S.values, stamp: S.stamp } });
    if (r.stamp) S.stamp = r.stamp;
    if (r.changed > 0) { toast("ok", `${r.changed} value${r.changed === 1 ? "" : "s"} saved in ${S.it.name}`); S.values = {}; S.preset = ""; S.code = null; scadBusy(S, ""); scadPresetsUI(S); scadDraw(S); return; }
    toast("warn", "Nothing to save: the values are already the file's own.");
  } catch (e) { fail(e); }
  scadBusy(S, "");
}
async function scadExport(S, format) {
  if (S.ro) { toast("warn", "Open this file from a folder to export it."); return; }
  scadBusy(S, format === "stl" ? "Exporting STL…" : "Exporting STEP… this can take a while");
  try {
    const r = await api("/_nx_ui/pc/scad/export", { method: "POST", json: { path: S.path, set: S.values, format } });
    toast("ok", `Exported ${r.name}`);
    if (PV.pane && PV.pane.body) refresh(PV.pane).catch(() => {});
  } catch (e) { fail(e); }
  if (!S.dead) scadBusy(S, "");
}
function lookAt(e, t, u) {
  let z = [e[0] - t[0], e[1] - t[1], e[2] - t[2]]; const zl = Math.hypot(...z) || 1; z = z.map(v => v / zl);
  let x = [u[1] * z[2] - u[2] * z[1], u[2] * z[0] - u[0] * z[2], u[0] * z[1] - u[1] * z[0]]; const xl = Math.hypot(...x) || 1; x = x.map(v => v / xl);
  const y = [z[1] * x[2] - z[2] * x[1], z[2] * x[0] - z[0] * x[2], z[0] * x[1] - z[1] * x[0]];
  const dot = (a, b) => a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
  return new Float32Array([x[0], y[0], z[0], 0, x[1], y[1], z[1], 0, x[2], y[2], z[2], 0, -dot(x, e), -dot(y, e), -dot(z, e), 1]);
}
function persp(fov, asp, n, f) {
  const t = 1 / Math.tan(fov / 2);
  return new Float32Array([t / asp, 0, 0, 0, 0, t, 0, 0, 0, 0, (f + n) / (n - f), -1, 0, 0, 2 * f * n / (n - f), 0]);
}
$("#pv3dFit").addEventListener("click", () => { if (PV.g3 && PV.g3.fit) PV.g3.fit(); });
/* Build 69 (milestone 5): G-code and DXF in the viewer, as in the iPhone app.
   G-code (and a sliced .gcode.3mf with its plates): the toolpath layer by layer, with travel moves,
   the slicer's summary and a Code tab. DXF: the drawing and its layouts (sheets), layers to show or hide,
   a ruler, pictures from the drawing's folder, text, and a 3D view for drawings with 3D faces.
   Both: wheel to zoom, drag to move, double-click or Fit to see all of it. */
const planN = v => { const a = Math.abs(v); return (a >= 1000 ? v.toFixed(0) : a >= 100 ? v.toFixed(1) : v.toFixed(2)).replace(/\.?0+$/, "") || "0"; };
const planDir = p => { const i = Math.max(p.lastIndexOf("\\"), p.lastIndexOf("/")); return i >= 0 ? p.slice(0, i + 1) : ""; };

/* A canvas that shows a flat drawing: world units → pixels with Y up, zoom around the pointer, drag to move. */
function plan2d(cv, opt) {
  const ctx = cv.getContext("2d");
  const V = { s: 1, ox: 0, oy: 0, box: opt.box, dead: false, raf: 0, w: 1, h: 1, dpr: 1 };
  const size = () => {
    const r = cv.getBoundingClientRect(); V.dpr = window.devicePixelRatio || 1;
    const w = Math.max(1, Math.round(r.width * V.dpr)), h = Math.max(1, Math.round(r.height * V.dpr));
    if (cv.width !== w || cv.height !== h) { cv.width = w; cv.height = h; }
    V.w = r.width || 1; V.h = r.height || 1;
  };
  V.fit = () => {
    size(); const b = V.box() || [0, 0, 1, 1], pad = 24;
    const w = Math.max(b[2] - b[0], 1e-9), h = Math.max(b[3] - b[1], 1e-9);
    V.s = Math.max(1e-12, Math.min((V.w - 2 * pad) / w, (V.h - 2 * pad) / h));
    V.ox = V.w / 2 - (b[0] + b[2]) / 2 * V.s; V.oy = V.h / 2 + (b[1] + b[3]) / 2 * V.s; V.draw();
  };
  V.world = (px, py) => [(px - V.ox) / V.s, (V.oy - py) / V.s];
  V.draw = () => { if (V.raf || V.dead) return; V.raf = requestAnimationFrame(() => { V.raf = 0; if (V.dead) return; size(); ctx.setTransform(V.dpr, 0, 0, V.dpr, 0, 0); ctx.clearRect(0, 0, V.w, V.h); opt.draw(ctx, V); }); };
  const zoom = (f, px, py) => { const [wx, wy] = V.world(px, py); V.s = Math.max(1e-12, Math.min(V.s * f, 1e12)); V.ox = px - wx * V.s; V.oy = py + wy * V.s; V.draw(); };
  V.zoom = f => zoom(f, V.w / 2, V.h / 2);
  const local = e => { const r = cv.getBoundingClientRect(); return [e.clientX - r.left, e.clientY - r.top]; };
  cv.addEventListener("wheel", e => { e.preventDefault(); const [x, y] = local(e); zoom(e.deltaY < 0 ? 1.15 : 1 / 1.15, x, y); }, { passive: false });
  cv.addEventListener("dblclick", e => { e.preventDefault(); V.fit(); });
  cv.addEventListener("pointerdown", e => {
    if (e.button !== 0 && e.button !== 1 && e.button !== 2) return;
    const [x0, y0] = local(e), sx = V.ox, sy = V.oy; let moved = false;
    cv.setPointerCapture(e.pointerId);
    const mv = ev => { const [x, y] = local(ev); if (!moved && Math.hypot(x - x0, y - y0) < 4) return; moved = true; cv.classList.add("grabbing"); V.ox = sx + x - x0; V.oy = sy + y - y0; V.draw(); };
    const up = ev => {
      cv.classList.remove("grabbing"); cv.removeEventListener("pointermove", mv); cv.removeEventListener("pointerup", up); cv.removeEventListener("pointercancel", up);
      if (!moved && ev.type === "pointerup" && e.button === 0 && opt.click) opt.click(...V.world(x0, y0));
    };
    cv.addEventListener("pointermove", mv); cv.addEventListener("pointerup", up); cv.addEventListener("pointercancel", up);
  });
  cv.addEventListener("contextmenu", e => e.preventDefault());
  const ro = new ResizeObserver(() => { const w = V.w, h = V.h; size(); if (Math.abs(V.w - w) > 1 || Math.abs(V.h - h) > 1) { V.ox += (V.w - w) / 2; V.oy += (V.h - h) / 2; } V.draw(); });
  ro.observe(cv);
  V.stop = () => { V.dead = true; ro.disconnect(); if (V.raf) cancelAnimationFrame(V.raf); };
  return V;
}

/* ---------------------------------------------------------------- G-code */
async function showGcode(path, it, my, plate) {
  const ab = new AbortController(); PV.g3 = { stop: () => ab.abort() };
  pvMsg("Reading the toolpath…");
  let buf;
  try { buf = await (await api(`/_nx_ui/pc/gcode?path=${q(path)}${plate ? "&plate=" + plate : ""}`, { raw: true, signal: ab.signal })).arrayBuffer(); }
  catch (e) { if (my === PV.seq && e.name !== "AbortError") { PV.g3 = null; pvMsg(why(e)); } return; }
  if (my !== PV.seq) return;
  let g;
  try {
    const n = new DataView(buf).getUint32(0, true), head = JSON.parse(new TextDecoder().decode(new Uint8Array(buf, 4, n)));
    const f = new Float32Array(buf, 4 + n), layers = []; let o = 0;
    for (const [z, pc, tc] of head.layers) { layers.push({ z, print: f.subarray(o, o + pc * 4), travel: f.subarray(o + pc * 4, o + (pc + tc) * 4) }); o += (pc + tc) * 4; }
    g = { head, layers };
  } catch (e) { PV.g3 = null; pvMsg("This G-code file can't be read."); return; }
  const h = g.head, sliced = /\.gcode\.3mf$/i.test(it.name);
  const wrap = document.createElement("div"); wrap.className = "plwrap";
  const plates = (h.plates || []).length > 1 ? `<select class="plsel" aria-label="Plate">${h.plates.map(p => `<option value="${p}"${p === h.plate ? " selected" : ""}>Plate ${p}</option>`).join("")}</select>` : "";
  wrap.innerHTML = `<div class="plbar"><div class="m3modes plmode"><button data-mode="p" class="on">Preview</button><button data-mode="c">Code</button></div>${plates}<label class="pltog"><input type="checkbox" class="pltravel"> Travel moves</label><span class="plsum"></span></div>
<div class="plstage"><canvas class="plcv" aria-label="Toolpath"></canvas><pre class="plcode" hidden></pre></div>
<div class="plfoot"><span class="pllayer"></span><div class="plslide"><button class="ib" data-l="-1" aria-label="Layer down">−</button><input type="range" class="plrange" min="0" value="0" aria-label="Layer"><button class="ib" data-l="1" aria-label="Layer up">+</button></div></div>`;
  pvBody.className = "vbody pv3dstage pvplan"; pvBody.innerHTML = ""; pvBody.appendChild(wrap);
  const L = g.layers, range = $(".plrange", wrap), cv = $(".plcv", wrap), code = $(".plcode", wrap), travel = $(".pltravel", wrap);
  let at = Math.max(0, L.length - 1), codeOk = false;
  range.max = String(Math.max(0, L.length - 1)); range.value = String(at); range.disabled = L.length < 2;
  $$("[data-l]", wrap).forEach(b => b.disabled = L.length < 2);
  const sum = [];
  if (h.slicer) sum.push(h.slicer); if (h.layerCount > 0) sum.push(`${h.layerCount} layers`); if (h.time) sum.push(h.time);
  if (h.grams != null) sum.push(`${h.grams.toFixed(1)}g`); else if (h.meters != null) sum.push(`${h.meters.toFixed(2)}m`);
  if (h.layerHeight != null) sum.push(`${h.layerHeight.toFixed(2)} mm layer`);
  if (h.nozzle != null && h.bed != null) sum.push(`${h.nozzle}°/${h.bed}°C`); else if (h.nozzle != null) sum.push(`Nozzle ${h.nozzle}°C`);
  if (h.truncated) sum.push("preview capped");
  $(".plsum", wrap).textContent = sum.length ? sum.join(" · ") : "G-code toolpath";
  const box = h.box ? [h.box[0], h.box[1], h.box[2], h.box[3]] : null;
  const line = (ctx, V, a) => { for (let i = 0; i + 3 < a.length; i += 4) { ctx.moveTo(V.ox + a[i] * V.s, V.oy - a[i + 1] * V.s); ctx.lineTo(V.ox + a[i + 2] * V.s, V.oy - a[i + 3] * V.s); } };
  const V = plan2d(cv, {
    box: () => box,
    draw: (ctx, V) => {
      if (!box || !L.length) return;
      ctx.lineCap = ctx.lineJoin = "round";
      ctx.strokeStyle = "rgba(18,34,59,.22)"; ctx.lineWidth = 0.75;
      ctx.strokeRect(V.ox + box[0] * V.s, V.oy - box[3] * V.s, (box[2] - box[0]) * V.s, (box[3] - box[1]) * V.s);
      // Up to 12 layers below, faintly, for context.
      ctx.beginPath(); for (let k = Math.max(0, at - 12); k < at; k++) line(ctx, V, L[k].print);
      ctx.strokeStyle = "rgba(60,70,90,.18)"; ctx.lineWidth = 1; ctx.stroke();
      const cur = L[at];
      if (travel.checked) { ctx.save(); ctx.beginPath(); line(ctx, V, cur.travel); ctx.setLineDash([3, 3]); ctx.strokeStyle = "rgba(255,149,0,.55)"; ctx.lineWidth = 0.75; ctx.stroke(); ctx.restore(); }
      ctx.beginPath(); line(ctx, V, cur.print); ctx.strokeStyle = "#1aa6b7"; ctx.lineWidth = 1.6; ctx.stroke();
    }
  });
  const show = () => {
    const l = L[at];
    $(".pllayer", wrap).textContent = !L.length ? "No toolpath moves found" : `Layer ${at + 1} of ${L.length} · Z = ${l.z.toFixed(2)} mm`;
    range.value = String(at); V.draw();
  };
  const step = d => { if (L.length < 2) return; at = Math.max(0, Math.min(L.length - 1, at + d)); show(); };
  range.addEventListener("input", () => { at = +range.value; show(); });
  $$("[data-l]", wrap).forEach(b => b.addEventListener("click", () => step(+b.dataset.l)));
  travel.addEventListener("change", () => V.draw());
  const sel = $(".plsel", wrap);
  if (sel) sel.addEventListener("change", () => { const p = +sel.value; V.stop(); showGcode(path, it, ++PV.seq, p); });
  const mode = async m => {
    $$(".plmode button", wrap).forEach(b => b.classList.toggle("on", b.dataset.mode === m));
    const c = m === "c"; code.hidden = !c; cv.hidden = c; $(".plfoot", wrap).hidden = c; $(".pltog", wrap).hidden = c;
    if (!c) { V.draw(); return; }
    if (codeOk) return; codeOk = true; code.textContent = "Loading…";
    try {
      let text, cut;
      if (sliced) { const r = await api(`/_nx_ui/pc/gcode-code?path=${q(path)}&plate=${h.plate || 1}`, { raw: true }); cut = r.headers.get("X-NX-Cut") === "1"; text = decodeText(await r.arrayBuffer()); }
      else { const r = await api(fileUrl(path), { raw: true, headers: { Range: `bytes=0-${TEXT_MAX - 1}` } }); text = decodeText(await r.arrayBuffer()); cut = (it.size || 0) > TEXT_MAX; if (cut) text = text.slice(0, text.lastIndexOf("\n") + 1); }
      code.textContent = (cut ? "; The Code tab shows the first 2 MB of this file.\n" : "") + text;
    } catch (e) { codeOk = false; code.textContent = why(e); }
  };
  $$(".plmode button", wrap).forEach(b => b.addEventListener("click", () => mode(b.dataset.mode)));
  if (!L.length) mode("c");
  PV.g3 = { stop: () => V.stop(), fit: () => V.fit(), step, esc: () => false };
  pv3dSize.textContent = h.size || ""; pv3d.hidden = false;
  requestAnimationFrame(() => { V.fit(); show(); });
  if (PV.testPlan) { const t = PV.testPlan; PV.testPlan = null; if (t.travel) { travel.checked = true; } if (t.layer != null) { at = Math.max(0, Math.min(L.length - 1, t.layer)); show(); } }
}

/* ---------------------------------------------------------------- DXF */
const DX_FG = "#12223b";
// Colors close to white (AutoCAD's black-on-white swap) use the foreground, so they show on the light page.
function dxInk(c) {
  if (c === "fg" || !c) return DX_FG;
  const r = parseInt(c.slice(1, 3), 16), g = parseInt(c.slice(3, 5), 16), b = parseInt(c.slice(5, 7), 16);
  return 0.299 * r + 0.587 * g + 0.114 * b > 235 ? DX_FG : c;
}
const DX_FONT = '100px "Segoe UI", Inter, sans-serif';
let dxMetrics = null;
function dxFont(ctx) {
  ctx.font = DX_FONT;
  if (!dxMetrics) { const m = ctx.measureText("H"), d = ctx.measureText("gjpqy"); dxMetrics = { cap: m.actualBoundingBoxAscent || 70, desc: d.actualBoundingBoxDescent || 22 }; }
  return dxMetrics;
}
// A label's lines, wrapped to its box, in font units (the font is 100 px).
function dxLines(ctx, l, unit, factor) {
  const out = [];
  for (const para of String(l.t).split("\n")) {
    if (!(l.wrap > 0)) { out.push(para); continue; }
    const limit = l.wrap / unit / factor; let cur = "";
    for (const w of para.split(" ")) { const c = cur ? cur + " " + w : w; if (cur && ctx.measureText(c).width > limit) { out.push(cur); cur = w; } else cur = c; }
    out.push(cur);
  }
  return out;
}
// Applies an affine T = [a, b, c, d, e, f] (world → screen) to a point or a vector.
const dxP = (T, x, y) => [T[0] * x + T[2] * y + T[4], T[1] * x + T[3] * y + T[5]];
const dxV = (T, x, y) => [T[0] * x + T[2] * y, T[1] * x + T[3] * y];

/* What a scene draws, made once per scene and set of hidden layers: one path for each line look, one fill for each color. */
function dxCache(scene, looks, hidden) {
  const key = [...hidden].sort().join("\u0001");
  if (scene._c && scene._c.key === key) return scene._c;
  const off = l => hidden.has(l);
  const strokes = new Map(), fills = new Map();
  for (const [pts, closed, look, layer] of scene.paths) {
    if (off(layer) || pts.length < 4) continue;
    let p = strokes.get(look); if (!p) strokes.set(look, p = new Path2D());
    p.moveTo(pts[0], pts[1]); for (let i = 2; i + 1 < pts.length; i += 2) p.lineTo(pts[i], pts[i + 1]); if (closed) p.closePath();
  }
  for (const [rings, ink, layer] of scene.fills) {
    if (off(layer)) continue;
    let p = fills.get(ink); if (!p) fills.set(ink, p = new Path2D());
    for (const r of rings) { if (r.length < 6) continue; p.moveTo(r[0], r[1]); for (let i = 2; i + 1 < r.length; i += 2) p.lineTo(r[i], r[i + 1]); p.closePath(); }
  }
  return (scene._c = { key, strokes, fills });
}

/* Draws a scene through T; k is pixels per drawing unit. Fills, then pictures, lines, dots and text, as in the iPhone app. */
function dxDraw(ctx, D, scene, T, k, hidden, dpr) {
  const C = dxCache(scene, D.looks, hidden), off = i => hidden.has(i);
  const set = () => ctx.setTransform(T[0] * dpr, T[1] * dpr, T[2] * dpr, T[3] * dpr, T[4] * dpr, T[5] * dpr);
  ctx.save(); set();
  for (const [ink, p] of C.fills) { ctx.fillStyle = dxInk(ink); ctx.fill(p, "evenodd"); }
  ctx.restore();
  for (const pic of scene.pictures) {
    if (off(pic.l)) continue;
    const img = D.pic(pic.f), o = dxP(T, pic.o[0] + pic.v[0], pic.o[1] + pic.v[1]), u = dxV(T, ...pic.u), v = dxV(T, ...pic.v);
    if (img && img.complete && img.naturalWidth) {
      ctx.save(); ctx.setTransform(u[0] / img.naturalWidth * dpr, u[1] / img.naturalWidth * dpr, -v[0] / img.naturalHeight * dpr, -v[1] / img.naturalHeight * dpr, o[0] * dpr, o[1] * dpr);
      ctx.drawImage(img, 0, 0); ctx.restore();
    } else {
      // A picture that isn't in the drawing's folder shows as a frame with its file name.
      const a = dxP(T, ...pic.o);
      ctx.save(); ctx.setTransform(dpr, 0, 0, dpr, 0, 0); ctx.strokeStyle = "rgba(120,130,150,.9)"; ctx.lineWidth = 1; ctx.beginPath();
      ctx.moveTo(a[0], a[1]); ctx.lineTo(a[0] + u[0], a[1] + u[1]); ctx.lineTo(a[0] + u[0] + v[0], a[1] + u[1] + v[1]); ctx.lineTo(a[0] + v[0], a[1] + v[1]); ctx.closePath();
      ctx.moveTo(a[0], a[1]); ctx.lineTo(a[0] + u[0] + v[0], a[1] + u[1] + v[1]); ctx.moveTo(a[0] + u[0], a[1] + u[1]); ctx.lineTo(a[0] + v[0], a[1] + v[1]); ctx.stroke();
      ctx.fillStyle = "rgba(90,100,120,1)"; ctx.font = '12px "Segoe UI", Inter, sans-serif'; ctx.fillText(pic.f || "Picture", Math.min(a[0], a[0] + v[0]) + 4, Math.min(a[1], a[1] + v[1]) + 16); ctx.restore();
    }
  }
  ctx.save(); set(); ctx.lineCap = "round"; ctx.lineJoin = "round";
  for (const [look, p] of C.strokes) {
    const [ink, weight, dashes, width] = D.looks[look];
    ctx.strokeStyle = dxInk(ink);
    ctx.lineWidth = width > 0 ? Math.max(width, 1 / k) : Math.max(weight, 1) / k;
    // Dashes too small to see on screen are drawn solid.
    const total = dashes.reduce((s, x) => s + x, 0);
    ctx.setLineDash(dashes.length && total * k > 3 ? dashes.map(x => Math.max(x, 0.5 / k)) : []);
    ctx.stroke(p);
  }
  ctx.restore();
  ctx.save(); ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
  for (const [pt, ink, layer] of scene.dots) {
    if (off(layer)) continue; const s = dxP(T, ...pt);
    ctx.fillStyle = dxInk(ink); ctx.beginPath(); ctx.arc(s[0], s[1], 1.6, 0, Math.PI * 2); ctx.fill();
  }
  ctx.restore();
  if (!scene.labels.length) return;
  ctx.save(); const M = dxFont(ctx); ctx.textBaseline = "alphabetic";
  for (const l of scene.labels) {
    if (off(l.l) || !(l.h > 0) || l.h * k < 1.2) continue;
    const unit = l.h / M.cap, factor = l.wf > 0 ? l.wf : 1, lines = dxLines(ctx, l, unit, factor);
    const widths = lines.map(s => ctx.measureText(s).width), widest = Math.max(0, ...widths);
    if (!(widest > 0)) continue;
    const lh = M.cap * 5 / 3 * (l.sp || 1), extra = (lines.length - 1) * lh;
    const first = l.va === 3 ? -M.cap : l.va === 2 ? -M.cap / 2 + extra / 2 : l.va === 1 ? M.desc + extra : 0;
    let sx = unit * factor, sy = unit;
    if (l.fit > 0) { const st = l.fit / (widest * sx); sx *= st; if (l.st) sy *= st; }
    // Font units: x along the text, y up from the baseline; the canvas draws y down, so it is flipped.
    const o = dxP(T, ...l.o), X = dxV(T, l.x[0] * sx, l.x[1] * sx), Y = dxV(T, l.y[0] * sy, l.y[1] * sy);
    ctx.setTransform(X[0] * dpr, X[1] * dpr, -Y[0] * dpr, -Y[1] * dpr, o[0] * dpr, o[1] * dpr);
    ctx.fillStyle = dxInk(l.i);
    lines.forEach((s, i) => { const x = l.ha === 1 ? -widths[i] / 2 : l.ha === 2 ? -widths[i] : 0; ctx.fillText(s, x, -(first - i * lh)); });
  }
  ctx.restore();
}

async function showDxf(path, it, my) {
  const ab = new AbortController(); PV.g3 = { stop: () => ab.abort() };
  pvMsg("Reading the drawing…");
  let D;
  try { D = await api(`/_nx_ui/pc/dxf?path=${q(path)}`, { signal: ab.signal }); }
  catch (e) { if (my === PV.seq && e.name !== "AbortError") { PV.g3 = null; pvMsg(why(e)); } return; }
  if (my !== PV.seq) return;
  if (!D || !Array.isArray(D.sheets) || !D.sheets.length) { PV.g3 = null; pvMsg("This DXF file can't be read."); return; }
  // Pictures come from the drawing's own folder, as on the iPhone; files inside an archive have none.
  const dir = it.arc ? "" : planDir(path), pics = new Map();
  D.pic = f => {
    if (!f || !dir) return null;
    if (pics.has(f)) return pics.get(f);
    const img = new Image(); img.onload = () => S.V && S.V.draw(); img.onerror = () => pics.set(f, null); img.src = fileUrl(dir + f); pics.set(f, img); return img;
  };
  const model = D.model || (D.sheets.find(s => s.isModel) || D.sheets[0]).scene;
  const S = { sheet: 0, hidden: new Set(), measuring: false, a: null, b: null, V: null, three: false, g3: null };
  const wrap = document.createElement("div"); wrap.className = "plwrap";
  const sheetSel = D.sheets.length > 1 ? `<select class="plsel dxsheet" aria-label="Sheet">${D.sheets.map((s, i) => `<option value="${i}">${esc(s.name)}</option>`).join("")}</select>` : "";
  wrap.innerHTML = `<div class="plbar">${sheetSel}<button class="btn gray sm dxlay">Layers</button><button class="btn gray sm dxruler">Measure</button>${D.has3d ? '<div class="m3modes dxmode"><button data-mode="2" class="on">2D</button><button data-mode="3">3D</button></div>' : ""}<span class="plsum dxcap"></span></div>
<div class="plstage"><canvas class="plcv" aria-label="Drawing"></canvas><div class="m3parts dxlayers" hidden><b>Layers</b><div class="m3tree"></div><div class="m3pa"><button class="btn gray sm" data-a="all">Show all</button><button class="btn gray sm" data-a="none">Hide all</button></div></div></div>`;
  pvBody.className = "vbody pv3dstage pvplan"; pvBody.innerHTML = ""; pvBody.appendChild(wrap);
  const cv = $(".plcv", wrap), stage = $(".plstage", wrap), panel = $(".dxlayers", wrap), cap = $(".dxcap", wrap);
  const sheet = () => D.sheets[S.sheet];
  const world = V => [V.s, 0, 0, -V.s, V.ox, V.oy];
  // Layers on this sheet: its own, plus the main drawing's when it has windows onto it.
  const layers = () => {
    const sh = sheet(), m = new Map();
    for (const sc of sh.isModel || !sh.viewports.length ? [sh.scene] : [model, sh.scene]) for (const [n, c, ink] of sc.layers) { const e = m.get(n); if (e) e[1] += c; else m.set(n, [n, c, ink]); }
    return [...m.values()].sort((a, b) => a[0] === "0" ? -1 : b[0] === "0" ? 1 : a[0].localeCompare(b[0], undefined, { numeric: true, sensitivity: "base" }));
  };
  // Hidden layers are kept by name; the scenes refer to layers by number.
  const idx = new Map(D.layerNames.map((n, i) => [n, i]));
  const hiddenIdx = names => { const s = new Set(); for (const n of names) if (idx.has(n)) s.add(idx.get(n)); return s; };
  const caption = () => {
    if (S.measuring) {
      if (S.a && S.b) { const dx = Math.abs(S.b[0] - S.a[0]), dy = Math.abs(S.b[1] - S.a[1]); cap.textContent = `L ${planN(Math.hypot(dx, dy))} ${D.unit}  ·  ΔX ${planN(dx)}  ·  ΔY ${planN(dy)}`; }
      else cap.textContent = S.a ? "Click the second point" : "Click the first point to measure";
    } else cap.textContent = sheet().isModel ? (D.size || "") : "";
    const n = S.hidden.size; $(".dxlay", wrap).textContent = n ? `Layers · ${n} off` : "Layers"; $(".dxlay", wrap).classList.toggle("on", n > 0);
    $(".dxlay", wrap).hidden = !layers().length; $(".dxruler", wrap).classList.toggle("on", S.measuring);
    cv.classList.toggle("measuring", S.measuring);
    const mode = $(".dxmode", wrap); if (mode) mode.hidden = !sheet().isModel;
  };
  const V = S.V = plan2d(cv, {
    box: () => sheet().box,
    click: (x, y) => { if (!S.measuring) return; if (!S.a || S.b) { S.a = [x, y]; S.b = null; } else S.b = [x, y]; caption(); V.draw(); },
    draw: (ctx, V) => {
      const sh = sheet(), T = world(V), dpr = V.dpr, hid = hiddenIdx(S.hidden);
      if (sh.paper) {
        // The sheet of paper: white with a soft edge.
        const a = dxP(T, sh.paper[0], sh.paper[3]), b = dxP(T, sh.paper[2], sh.paper[1]);
        ctx.save(); ctx.shadowColor = "rgba(18,40,80,.18)"; ctx.shadowBlur = 18; ctx.fillStyle = "#fff"; ctx.fillRect(a[0], a[1], b[0] - a[0], b[1] - a[1]); ctx.restore();
        ctx.strokeStyle = "rgba(150,150,150,1)"; ctx.lineWidth = 1; ctx.strokeRect(a[0], a[1], b[0] - a[0], b[1] - a[1]);
      }
      // A layout window shows the main drawing, cut to its frame and scaled.
      for (const vp of sh.viewports) {
        const a = dxP(T, vp.c[0] - vp.w / 2, vp.c[1] + vp.h / 2), b = dxP(T, vp.c[0] + vp.w / 2, vp.c[1] - vp.h / 2);
        const sc = vp.vh > 0 ? vp.h / vp.vh : 1, co = Math.cos(vp.tw), si = Math.sin(vp.tw), s = V.s, t = vp.t;
        const M = [s * sc * co, s * sc * si, s * sc * si, -s * sc * co,
          V.ox + s * (vp.c[0] - sc * vp.vc[0] - sc * (co * t[0] + si * t[1])),
          V.oy - s * (vp.c[1] - sc * vp.vc[1] + sc * (si * t[0] - co * t[1]))];
        ctx.save(); ctx.beginPath(); ctx.rect(a[0], a[1], b[0] - a[0], b[1] - a[1]); ctx.clip();
        dxDraw(ctx, D, model, M, s * sc, new Set([...hid, ...hiddenIdx(vp.hidden)]), dpr);
        ctx.restore(); ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
      }
      dxDraw(ctx, D, sh.scene, T, V.s, hid, dpr);
      ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
      if (S.measuring && S.a) {
        const a = dxP(T, ...S.a); ctx.fillStyle = ctx.strokeStyle = "#ff9500";
        if (S.b) { const b = dxP(T, ...S.b); ctx.lineWidth = 2; ctx.lineCap = "round"; ctx.beginPath(); ctx.moveTo(a[0], a[1]); ctx.lineTo(b[0], b[1]); ctx.stroke(); ctx.beginPath(); ctx.arc(b[0], b[1], 4, 0, Math.PI * 2); ctx.fill(); }
        ctx.beginPath(); ctx.arc(a[0], a[1], 4, 0, Math.PI * 2); ctx.fill();
      }
    }
  });
  const fillLayers = () => {
    const rows = layers();
    $(".m3tree", panel).innerHTML = rows.map(([n, c, ink]) => `<label class="dxrow"><input type="checkbox" data-n="${esc(n)}"${S.hidden.has(n) ? "" : " checked"}><span class="dxdot" style="background:${esc(dxInk(ink))}"></span><span class="dxname">${esc(n)}</span><span class="dxn">${c}</span></label>`).join("");
  };
  panel.addEventListener("change", e => { const b = e.target.closest("input[data-n]"); if (!b) return; if (b.checked) S.hidden.delete(b.dataset.n); else S.hidden.add(b.dataset.n); caption(); V.draw(); });
  $$("[data-a]", panel).forEach(b => b.addEventListener("click", () => { if (b.dataset.a === "all") S.hidden.clear(); else layers().forEach(([n]) => S.hidden.add(n)); fillLayers(); caption(); V.draw(); }));
  $(".dxlay", wrap).addEventListener("click", () => { panel.hidden = !panel.hidden; if (!panel.hidden) fillLayers(); });
  $(".dxruler", wrap).addEventListener("click", () => { S.measuring = !S.measuring; S.a = S.b = null; caption(); V.draw(); });
  const sel = $(".dxsheet", wrap);
  if (sel) sel.addEventListener("change", () => { S.sheet = +sel.value; S.a = S.b = null; if (!panel.hidden) fillLayers(); caption(); V.fit(); });
  // 3D: the main drawing's 3D faces and lines in the 3D view, as on the iPhone.
  const to3d = on => {
    $$(".dxmode button", wrap).forEach(b => b.classList.toggle("on", b.dataset.mode === (on ? "3" : "2")));
    if (on === S.three) return; S.three = on;
    if (on) {
      const m = dxModel(D.m3), w3 = document.createElement("div"); w3.className = "m3wrap"; w3.innerHTML = m3html(false);
      const gl = $("canvas.m3gl", w3).getContext("webgl2", { antialias: true, alpha: true, premultipliedAlpha: true, stencil: true });
      if (!gl) { S.three = false; cap.textContent = "This PC's graphics can't show 3D here."; return; }
      cv.hidden = true; panel.hidden = true; stage.appendChild(w3);
      $(".dxlay", wrap).hidden = $(".dxruler", wrap).hidden = true; if (sel) sel.hidden = true;
      S.g3 = view3d(w3, $("canvas.m3gl", w3), gl, m, false);
    } else {
      if (S.g3) { S.g3.stop(); S.g3 = null; } const w3 = $(".m3wrap", stage); if (w3) w3.remove();
      cv.hidden = false; $(".dxruler", wrap).hidden = false; if (sel) sel.hidden = false; caption(); V.fit();
    }
  };
  $$(".dxmode button", wrap).forEach(b => b.addEventListener("click", () => to3d(b.dataset.mode === "3")));
  PV.g3 = {
    stop: () => { V.stop(); if (S.g3) S.g3.stop(); },
    fit: () => { if (S.g3) { if (S.g3.fit) S.g3.fit(); } else V.fit(); },
    esc: () => { if (S.g3 && S.g3.esc && S.g3.esc()) return true; if (!panel.hidden) { panel.hidden = true; return true; } if (S.measuring) { S.measuring = false; S.a = S.b = null; caption(); V.draw(); return true; } return false; }
  };
  pv3dSize.textContent = D.unit && D.unit !== "units" ? `Units: ${D.unit}` : ""; pv3d.hidden = false;
  caption();
  requestAnimationFrame(() => V.fit());
  if (PV.testPlan) {
    const t = PV.testPlan; PV.testPlan = null;
    if (t.sheet != null && D.sheets[t.sheet]) { S.sheet = t.sheet; if (sel) sel.value = String(t.sheet); caption(); requestAnimationFrame(() => V.fit()); }
    if (t.layers) { panel.hidden = false; fillLayers(); }
    if (t.measure) { S.measuring = true; caption(); requestAnimationFrame(() => requestAnimationFrame(() => { const b = sheet().box; if (b) { S.a = [b[0], b[1]]; S.b = [b[2], b[3]]; caption(); V.draw(); } })); }
    if (t.three && D.has3d) requestAnimationFrame(() => to3d(true));
  }
}
// The 3D view's model from a drawing's faces and lines.
function dxModel(m3) {
  const tris = new Float32Array(m3 ? m3.t : []), lines = new Float32Array(m3 ? m3.l : []);
  const box = (a, from, to) => {
    const lo = [Infinity, Infinity, Infinity], hi = [-Infinity, -Infinity, -Infinity];
    for (let i = from; i + 2 < to; i += 3) for (let k = 0; k < 3; k++) { const v = a[i + k]; if (v < lo[k]) lo[k] = v; if (v > hi[k]) hi[k] = v; }
    return [lo, hi];
  };
  const groups = (m3 ? m3.g : []).map(([color, start, count]) => { const g = { color: color >>> 0, start, count, part: -1 }; [g.lo, g.hi] = box(tris, start, start + count); return g; });
  const [lo, hi] = box(tris, 0, tris.length), [llo, lhi] = box(lines, 0, lines.length);
  for (let k = 0; k < 3; k++) { lo[k] = Math.min(lo[k], llo[k]); hi[k] = Math.max(hi[k], lhi[k]); }
  if (!isFinite(lo[0])) { lo.fill(0); hi.fill(0); }
  return { info: null, tris, lines, groups, lineGroups: lines.length ? [{ start: 0, count: lines.length, part: -1 }] : [], parts: [], noEdges: false, lo, hi, size: [hi[0] - lo[0], hi[1] - lo[1], hi[2] - lo[2]] };
}
document.addEventListener("keydown", e => {
  if (pcv.hidden || !PV.g3 || !PV.g3.step || (e.target.closest && e.target.closest("input,textarea,select"))) return;
  if (e.key === "ArrowUp" || e.key === "PageUp") { e.preventDefault(); PV.g3.step(e.key === "PageUp" ? 10 : 1); }
  else if (e.key === "ArrowDown" || e.key === "PageDown") { e.preventDefault(); PV.g3.step(e.key === "PageDown" ? -10 : -1); }
});
})();
