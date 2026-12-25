const APP = "http://127.0.0.1:41537";
const MAX_PER_TAB = 40;

// ---- Talking to the app

async function callApp(path, body = {}) {
  let response;
  try {
    response = await fetch(APP + path, {
      method: "POST", headers: { "content-type": "application/json" },
      body: JSON.stringify(body), credentials: "omit", signal: AbortSignal.timeout(45000),
    });
  } catch {
    throw new Error("Downstream isn't running. Open the app and try again.");
  }
  const json = await response.json().catch(() => ({}));
  if (!response.ok) throw new Error(json.error || "Downstream couldn't do that.");
  return json;
}

async function cookiesFor(url, incognito) {
  if (incognito) return null; // private-window sessions are never passed on
  try {
    const list = await chrome.cookies.getAll({ url });
    return list.length ? list.map((c) => `${c.name}=${c.value}`).join("; ") : null;
  } catch { return null; }
}

async function buildRequest(media, extra = {}) {
  if (media.kind === "page") return { url: media.url, kind: "page", title: media.title || null, ...extra }; // no cookies
  return {
    url: media.url, kind: media.kind, title: media.title || null, referer: media.referer || null,
    userAgent: navigator.userAgent, cookies: await cookiesFor(media.url, media.incognito), ...extra,
  };
}

// ---- Finding media in network traffic

const STREAMS = { "application/vnd.apple.mpegurl": "hls", "application/x-mpegurl": "hls", "audio/mpegurl": "hls", "audio/x-mpegurl": "hls", "application/dash+xml": "dash" };
const FILE_EXTENSIONS = /\.(mp4|m4v|webm|mov|mkv|flv|avi|mp3|m4a|ogg|oga|ogv|wav|flac|aac)$/i;
const FRAGMENTS = /\.(ts|m4s|m4f|cmfv|cmfa|vtt|key|init)$/i;
// These sites deliver video in private formats, so what goes over the wire isn't a usable file.
const UNUSABLE_HOSTS = /(^|\.)(googlevideo\.com|nflxvideo\.net)$/i;

function classify(details) {
  const header = (name) => details.responseHeaders?.find((h) => h.name.toLowerCase() === name)?.value;
  const url = new URL(details.url);
  if (UNUSABLE_HOSTS.test(url.hostname) || details.statusCode >= 300) return null;
  const type = (header("content-type") || "").split(";")[0].trim().toLowerCase();
  if (STREAMS[type]) return { kind: STREAMS[type] };
  if (/\.m3u8$/i.test(url.pathname)) return { kind: "hls" };
  if (/\.mpd$/i.test(url.pathname)) return { kind: "dash" };
  if (FRAGMENTS.test(url.pathname) || type === "video/mp2t" || type === "video/iso.segment") return null;
  const isMedia = /^(video|audio)\//.test(type) || (FILE_EXTENSIONS.test(url.pathname) && /^(application|binary)\/octet-stream$|^$/.test(type));
  if (!isMedia) return null;
  const total = /\/(\d+)$/.exec(header("content-range") || "")?.[1] ?? header("content-length");
  const size = total ? Number(total) : null;
  if (size !== null && size < 100 * 1024) return null; // interface sounds and stream fragments
  return { kind: "file", size, type };
}

const PAGE_SITES = /(^|\.)(youtube\.com|youtube-nocookie\.com|youtu\.be)$/i;
const isPageSite = (url) => { try { return PAGE_SITES.test(new URL(url).hostname); } catch { return false; } };

// Updates are chained so that simultaneous requests don't overwrite each other.
let chain = Promise.resolve();
function update(tabId, change) {
  const run = chain.then(async () => {
    const key = `tab${tabId}`;
    const list = (await chrome.storage.session.get(key))[key] || [];
    const next = change(list);
    if (!next) return;
    await chrome.storage.session.set({ [key]: next });
    await chrome.action.setBadgeBackgroundColor({ color: "#0b7285" });
    await chrome.action.setBadgeText({ tabId, text: next.length ? String(next.length) : "" });
  }).catch(() => {});
  chain = run;
  return run;
}

function remember(tabId, media) {
  return update(tabId, (list) => (list.some((m) => m.url === media.url) ? null : [...list, media].slice(-MAX_PER_TAB)));
}

chrome.webRequest.onHeadersReceived.addListener((details) => {
  if (details.tabId < 0) return;
  const found = classify(details);
  if (!found) return;
  const from = details.initiator && details.initiator !== "null" ? details.initiator + "/" : null;
  (async () => {
    const tab = await chrome.tabs.get(details.tabId).catch(() => null);
    await remember(details.tabId, { ...found, url: details.url, referer: from, title: tab?.title || "", incognito: !!tab?.incognito, frameId: details.frameId });
  })();
}, { urls: ["http://*/*", "https://*/*"], types: ["media", "xmlhttprequest", "main_frame", "sub_frame", "object", "other"] }, ["responseHeaders"]);

chrome.webRequest.onBeforeRequest.addListener((d) => {
  if (d.tabId >= 0) update(d.tabId, () => []);
}, { urls: ["http://*/*", "https://*/*"], types: ["main_frame"] });
chrome.tabs.onRemoved.addListener((id) => chrome.storage.session.remove(`tab${id}`));

// ---- Turning what was found into choices

function sizeLabel(n) {
  if (!n) return "";
  return n >= 1e9 ? (n / 1e9).toFixed(1) + " GB" : n >= 1e6 ? Math.round(n / 1e6) + " MB" : Math.round(n / 1e3) + " KB";
}
function nameOf(url) {
  try { return decodeURIComponent(new URL(url).pathname.split("/").pop()) || new URL(url).hostname; } catch { return "video"; }
}

// Each choice: { label, detail, media, extra }
async function choices(tabId, pageUrl, title) {
  await callApp("/ping");
  if (isPageSite(pageUrl)) return pageChoices(pageUrl, title);
  await chain;
  const key = `tab${tabId}`;
  const list = (await chrome.storage.session.get(key))[key] || [];
  const results = await Promise.all(list.map(async (media) => {
    if (media.kind === "file") {
      const kind = media.type?.startsWith("audio/") ? "Audio" : "Video";
      return { media, items: [{ label: `${kind} file`, detail: [sizeLabel(media.size), nameOf(media.url)].filter(Boolean).join(", "), media }], children: [] };
    }
    try {
      const info = await callApp("/inspect", await buildRequest(media));
      if (!info.isMaster) return { media, items: [{ label: "Video stream", detail: nameOf(media.url), media }], children: [] };
      return {
        media,
        children: media.kind === "hls" ? info.variants.flatMap((v) => [v.url, v.audioURL]) : [],
        items: info.variants.map((v) => ({
          label: v.label, detail: v.bandwidth ? `${(v.bandwidth / 1e6).toFixed(1)} Mbps` : "",
          media: media.kind === "dash" ? media : { ...media, url: v.url },
          extra: { audioURL: v.audioURL || null, variantID: v.variantID || null },
        })),
      };
    } catch (e) {
      return { media, items: [{ label: "Video can't be downloaded", detail: e.message, disabled: true }], children: [] };
    }
  }));
  // A playlist and its individual qualities all show up in traffic; keep only the playlist.
  const covered = new Set(results.flatMap((r) => r.children).filter(Boolean));
  const found = results.filter((r) => !covered.has(r.media.url)).reverse().flatMap((r) => r.items);
  if (found.some((c) => !c.disabled) || !/^https?:/.test(pageUrl || "")) return found;
  // Nothing usable in the traffic: ask the app whether it knows how this site works.
  try { return await pageChoices(pageUrl, title); } catch (e) { if (found.length) return found; throw e; }
}

async function pageChoices(url, title) {
  if (isPageSite(url) && !/^https?:\/\/(youtu\.be\/.|[^/]*\/(watch|shorts\/|embed\/|live\/|clip\/))/i.test(url)) throw new Error("Open the video first, then try again.");
  const media = { kind: "page", url, title };
  const info = await callApp("/inspect", { url, kind: "page" });
  return info.variants.map((v) => ({ label: v.label, detail: title || "", media, extra: { variantID: v.variantID || null } }));
}

async function download(choice) {
  if (!choice?.media?.url) throw new Error("Nothing to download.");
  await callApp("/download", await buildRequest(choice.media, choice.extra || {}));
}

chrome.runtime.onMessage.addListener((message, sender, reply) => {
  if (sender.id !== chrome.runtime.id) return;
  const tabId = sender.tab?.id ?? message.tabId;
  const work = {
    choices: async () => {
      // A video that came from the cache never appears in traffic, but the page knows its address.
      if (sender.tab && /^https?:/.test(message.src || "") && !UNUSABLE_HOSTS.test(new URL(message.src).hostname)) {
        const kind = /\.m3u8($|\?)/i.test(message.src) ? "hls" : "file";
        await remember(tabId, { kind, url: message.src, referer: sender.origin ? sender.origin + "/" : null, title: sender.tab.title || "", incognito: sender.tab.incognito, size: null });
      }
      const tab = sender.tab || (await chrome.tabs.get(tabId).catch(() => null));
      return choices(tabId, sender.tab ? sender.url : tab?.url, tab?.title || "");
    },
    download: () => download(message.choice),
  }[message.type];
  if (!work) return;
  work().then((value) => reply({ ok: true, value }), (e) => reply({ ok: false, error: e.message }));
  return true;
});

// ---- Right-click menu

chrome.runtime.onInstalled.addListener(() => {
  chrome.contextMenus.create({ id: "downstream", title: "Download with Downstream", contexts: ["link", "video", "audio"] });
});
function flash(tabId, text) {
  chrome.action.setBadgeText({ tabId, text });
  setTimeout(() => update(tabId, (list) => list), 2000);
}
chrome.contextMenus.onClicked.addListener(async (info, tab) => {
  const url = info.srcUrl || info.linkUrl;
  try {
    const page = info.frameUrl || info.pageUrl;
    if (info.srcUrl && !/^https?:/.test(info.srcUrl)) await download({ media: { url: page, kind: "page", title: tab?.title } });
    else if (!/^https?:/.test(url || "")) throw new Error("Not a direct link");
    else
    await download({ media: { url, referer: page ? new URL(page).origin + "/" : null, incognito: tab?.incognito } });
    if (tab) flash(tab.id, "✓");
  } catch { if (tab) flash(tab.id, "!"); }
});

// ---- Optional: take over the browser's own downloads

chrome.downloads.onCreated.addListener(async (item) => {
  const { takeOver } = await chrome.storage.local.get("takeOver");
  const url = item.finalUrl || item.url;
  if (!takeOver || item.incognito || item.state !== "in_progress" || !/^https?:/.test(url)) return;
  if (Date.now() - Date.parse(item.startTime) > 15000) return; // restored from an earlier session
  try {
    await chrome.downloads.pause(item.id);
    await download({ media: { url, referer: item.referrer || null } });
    await chrome.downloads.cancel(item.id);
    await chrome.downloads.erase({ id: item.id });
  } catch {
    chrome.downloads.resume(item.id).catch(() => {}); // the browser finishes the job itself
  }
});
