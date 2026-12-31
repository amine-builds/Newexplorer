#!/usr/bin/env node
// Build 81. Run from the repository root with node Scripts/test_pairing_token81.cjs.
// Settings > Connections > Pair over Wi-Fi in the Companion's window: the real code from app.js with a mock engine and window.
// The pairing token and the certificate stand under the address while the QR code is there. They go and come back together with the code.
// The row follows "Share over Wi-Fi" when Settings is opened and when the engine's status says so, not only after a click on its tab.
"use strict";
const fs = require("fs"), path = require("path"), vm = require("vm"), assert = require("assert");
const file = process.argv[2] || "Companion/ui/app.js";
const src = fs.readFileSync(file, "utf8").replace(/\r\n/g, "\n"), html = fs.readFileSync(path.join(path.dirname(file), "index.html"), "utf8");
const a = src.indexOf('const cRoot = $("#cRoot", sp)'), b = src.indexOf("\n}\n", src.indexOf("function connInfo()")) + 3;
assert.ok(a > 0 && b > a, "Pair over Wi-Fi code not found in app.js");
const shown = src.match(/^onShow\.settings = .*$/m); assert.ok(shown, "onShow.settings not found in app.js");

const els = {}, asked = [];
class Image { set src(v) { this.url = v; asked.push(this); } get src() { return this.url; } }
const ctx = { $: id => els[id] || (els[id] = { id, textContent: "", hidden: true, classList: { contains: () => id === "#paneConn" } }), sp: {}, onShow: {}, trustLoad: () => {}, NATIVE: {}, q: encodeURIComponent, anim: () => {}, Image, ST: null };
vm.createContext(ctx);
vm.runInContext(src.slice(a, b) + "\nthis.connInfo = connInfo;\n" + shown[0], ctx);

const TOKEN = "K7JK-8BAZ-577T", engine = { lan_enabled: true, lan_url: "https://192.0.2.10:8443", lan_fingerprint: "AA:BB", lan_token: TOKEN };
const status = change => { ctx.ST = { ...engine, ...change }; ctx.connInfo(); };
const code = () => !els["#cQrImg"].hidden, token = () => els["#cQrToken"].hidden ? null : els["#cQrToken"].textContent, note = () => els["#cQrNote"].textContent;
const cert = () => els["#cQrCert"].hidden ? null : els["#cQrCert"].textContent;
const both = (there, when) => { assert.equal(code(), there, "QR code " + when); assert.equal(token(), there ? "Pairing token: " + TOKEN : null, "token " + when);
  assert.equal(cert(), there ? "Certificate (SHA-256): AA:BB" : null, "certificate " + when); };

// Wi-Fi is shared: both come when the code is loaded, under the address.
status(); both(false, "before the code is loaded");
asked.at(-1).onload(); both(true, "with the code");
assert.equal(note(), "https://192.0.2.10:8443");
// The same status again changes nothing and loads nothing.
status(); both(true, "after the same status"); assert.equal(asked.length, 1);
// "Share over Wi-Fi" is turned off: both go. Turned on again: both come back.
status({ lan_enabled: false }); both(false, "while Wi-Fi is off");
assert.equal(note(), "Turn on Share over Wi-Fi on Home to pair over Wi-Fi.");
status(); assert.equal(asked.length, 2, "the code is loaded again after Wi-Fi was off"); asked.at(-1).onload(); both(true, "after Wi-Fi was off");
// The same on Home while Settings is closed: the row is right as soon as Settings is opened, without a click on its tab.
ctx.ST = { ...engine, lan_enabled: false }; ctx.onShow.settings(); both(false, "when Settings is opened while Wi-Fi is off");
ctx.ST = { ...engine }; ctx.onShow.settings(); asked.at(-1).onload(); both(true, "when Settings is opened after Wi-Fi was turned on");
assert.match(src, /prev\.lan_enabled !== st\.lan_enabled\) connInfo\(\);/, "a change of Share over Wi-Fi in the engine's status refreshes the row");
// The PC has another address, and the code isn't ready yet: both go, and the next status tries again.
status({ lan_url: "https://192.0.2.11:8443" }); asked.at(-1).onerror(); both(false, "when the code isn't ready");
assert.equal(note(), "The pairing code isn't ready yet. Check that Share over Wi-Fi is on.");
status({ lan_url: "https://192.0.2.11:8443" }); asked.at(-1).onload(); both(true, "when the code is ready");
// Without a token from the engine there is no empty line.
status({ lan_url: "https://192.0.2.12:8443", lan_token: "" }); asked.at(-1).onload(); assert.equal(token(), null); assert.equal(code(), true);
// Build 85: this PC is in no network (the Companion started before the Wi-Fi was there). The code goes, a sentence says why, and nothing is loaded.
status(); asked.at(-1).onload(); both(true, "before the network goes");
const before = asked.length; status({ lan_url: "" }); both(false, "without a network"); assert.equal(asked.length, before);
assert.equal(note(), "This PC isn't connected to a network. The code appears as soon as it is.");
// The network is there: the code comes by itself, with the new address.
status({ lan_url: "https://198.51.100.7:8443" }); assert.equal(asked.length, before + 1); asked.at(-1).onload(); both(true, "with the network");
assert.equal(note(), "https://198.51.100.7:8443");
// A picture asked for with the old address comes late: it doesn't show itself, and it takes no code away.
status({ lan_url: "https://198.51.100.8:8443" }); const late = asked.at(-1); status({ lan_url: "" }); late.onload(); both(false, "after a late picture");
status(); asked.at(-1).onload(); late.onerror(); both(true, "after a late error"); assert.equal(note(), "https://192.0.2.10:8443");
assert.match(src, /prev\.lan_url !== st\.lan_url \|\|/, "a change of the address in the engine's status refreshes the row");
// The page has the line, hidden at first and selectable, and both notes name the switch as Home does.
assert.match(html, /<div class="path" id="cQrNote"><\/div><div class="path sel-text" id="cQrToken" hidden><\/div><div class="path sel-text" id="cQrCert" hidden><\/div>/);
assert.ok(html.includes(">Share over Wi-Fi<"), "the switch on Home has another name");
console.log("PAIRING TOKEN OK: with the code, Wi-Fi off and on again, Settings opened later, code not ready, no token, no network, another address");
