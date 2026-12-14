"use strict";

const root = document.documentElement;
document.getElementById("theme").addEventListener("click", () => {
  const next = root.dataset.theme === "dark" ? "light" : "dark";
  root.dataset.theme = next;
  try {
    localStorage.setItem("nx-theme", next);
  } catch {}
});
const menu = document.querySelector(".menu");
const links = document.getElementById("links");
function showMenu(open) {
  menu.setAttribute("aria-expanded", String(open));
  links.classList.toggle("open", open);
}
menu.addEventListener("click", () => showMenu(!links.classList.contains("open")));
links.addEventListener("click", () => showMenu(false));
document.addEventListener("keydown", (event) => {
  if (event.key === "Escape" && links.classList.contains("open")) {
    showMenu(false);
    menu.focus();
  }
});
const waves = document.querySelector(".waves");
for (let n = 0; n < 52; n++) {
  const line = document.createElementNS("http://www.w3.org/2000/svg", "path");
  line.setAttribute(
    "d",
    "M0 " +
      (700 + n * 6) +
      " C610 " +
      (620 - n * 7) +
      " 690 " +
      (270 + n * 11) +
      " 1010 " +
      (380 + n * 6) +
      " S1310 " +
      (165 + n * 11) +
      " 1510 " +
      (40 + n * 7),
  );
  waves.append(line);
}

// Keep the reviewed build and its notes together. Surface separate newer builds above
// the fold without changing the minimum OS, signing notes or hashes for build 56.
const ownerRepo = "amine-builds/Newexplorer";
const releases = "https://github.com/" + ownerRepo + "/releases";
const patterns = {
  iPhone: /^NewExplorer-v(\d+\.\d+\.\d+)-unsigned\.ipa$/,
  Windows: /^NewExplorer-Companion-v(\d+\.\d+\.\d+)-Setup\.exe$/,
};
function compare(a, b) {
  const x = a.split(".").map(Number),
    y = b.split(".").map(Number);
  return x[0] - y[0] || x[1] - y[1] || x[2] - y[2];
}
function selectAssets(rows) {
  const result = new Map();
  for (const row of rows) {
    if (
      !row ||
      row.draft !== false ||
      typeof row.prerelease !== "boolean" ||
      !Number.isFinite(Date.parse(row.published_at)) ||
      !Array.isArray(row.assets) ||
      !/^[a-zA-Z0-9][a-zA-Z0-9._-]*$/.test(row.tag_name)
    )
      continue;
    const channel = row.prerelease ? "prerelease" : "stable";
    for (const file of row.assets) {
      if (
        !file ||
        file.state !== "uploaded" ||
        !(file.size > 0) ||
        file.browser_download_url !== releases + "/download/" + row.tag_name + "/" + file.name
      )
        continue;
      for (const [platform, pattern] of Object.entries(patterns)) {
        const version = pattern.exec(file.name)?.[1];
        if (!version) continue;
        const key = platform + " " + channel;
        const old = result.get(key);
        if (old && compare(old.version, version) >= 0) continue;
        result.set(key, {
          platform,
          channel,
          version,
          url: file.browser_download_url,
          notes: releases + "/tag/" + row.tag_name,
          date: row.published_at.slice(0, 10),
        });
      }
    }
  }
  return result;
}

async function refresh() {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 6000);
  try {
    const response = await fetch("https://api.github.com/repos/" + ownerRepo + "/releases?per_page=100", {
      signal: controller.signal,
      credentials: "omit",
      referrerPolicy: "no-referrer",
    });
    if (!response.ok) return;
    const rows = await response.json();
    if (!Array.isArray(rows) || !rows.length) return;
    const entries = selectAssets(rows);
    if (!entries.size) return;
    const updates = document.createDocumentFragment();
    for (const item of entries.values()) {
      if (item.channel === "prerelease" && compare(item.version, "1.0.56") <= 0) continue;
      const line = document.createElement("p");
      const asset = document.createElement("a");
      asset.href = item.url;
      asset.textContent = item.platform + " " + item.version + " · " + item.channel;
      const notes = document.createElement("a");
      notes.href = item.notes;
      notes.textContent = "Notes";
      line.append(asset, " · " + item.date + " · ", notes);
      updates.append(line);
    }
    if (updates.childNodes.length) {
      document.getElementById("updates").replaceChildren(updates);
      document.getElementById("availability").textContent =
        "See the additional platform downloads above for current release notes and requirements.";
    }
  } finally {
    clearTimeout(timer);
  }
}
refresh().catch(() => {
  /* The static download links remain available offline or on rate limits. */
});
