(() => {
  if (window.__downstream) return;
  window.__downstream = true;

  const host = document.createElement("div");
  host.style.cssText = "all:initial;position:fixed;z-index:2147483647;top:0;left:0;display:none";
  const root = host.attachShadow({ mode: "closed" });
  root.innerHTML = `<style>
    * { box-sizing: border-box; font: 13px/1.35 -apple-system, system-ui, sans-serif; }
    .main { display: flex; gap: 6px; align-items: center; border: 0; border-radius: 8px; padding: 7px 12px; background: #0b7285; color: #fff; font-weight: 600; cursor: pointer; box-shadow: 0 2px 8px #0006; }
    .main:hover { background: #095c6b; }
    .menu { display: none; margin-top: 6px; width: 270px; max-height: 260px; overflow: auto; background: #fff; color: #1c2326; border-radius: 10px; padding: 5px; box-shadow: 0 6px 24px #0007; }
    .menu.open { display: block; }
    .item { display: block; width: 100%; text-align: left; border: 0; background: none; color: inherit; padding: 7px 9px; border-radius: 6px; cursor: pointer; }
    .item:hover:not(:disabled), .item:focus-visible { background: #e3f1f4; }
    .item b { font-weight: 600; } .item span, .note { color: #5a666b; }
    .item span { display: block; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; font-size: 12px; }
    .item:disabled { cursor: default; } .item:disabled span { white-space: normal; }
    .note { padding: 8px 9px; }
  </style><button class="main" type="button"><svg width="13" height="13" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"><path d="M8 2v8M4.5 7 8 10.5 11.500 7M2.500 14h11"/></svg>Download</button><div class="menu"></div>`;
  const button = root.querySelector(".main"), menu = root.querySelector(".menu");
  let video = null, timer = null;

  const ask = (message) => new Promise((resolve) => {
    try {
      chrome.runtime.sendMessage(message, (r) => resolve(chrome.runtime.lastError || !r ? { ok: false, error: "Reload this page and try again." } : r));
    } catch { resolve({ ok: false, error: "The extension was updated. Reload this page." }); }
  });
  const isOpen = () => menu.classList.contains("open");

  function hide() { host.style.display = "none"; menu.classList.remove("open"); video = null; }
  function hideSoon() { clearTimeout(timer); timer = setTimeout(() => { if (!isOpen()) hide(); }, 2500); }
  function place() {
    if (!video) return;
    const r = video.getBoundingClientRect();
    if (!video.isConnected || r.width < 200 || r.height < 110 || r.bottom < 40 || r.top > innerHeight) return hide();
    host.style.left = Math.max(8, Math.min(innerWidth - 120, r.left + 10)) + "px";
    host.style.top = Math.max(8, r.top + 10) + "px";
  }
  function show(v) {
    if (v !== video) { video = v; menu.classList.remove("open"); }
    const parent = document.fullscreenElement && document.fullscreenElement !== v ? document.fullscreenElement : document.documentElement;
    if (host.parentNode !== parent) parent.append(host);
    host.style.display = "block";
    place(); hideSoon();
  }

  // Players cover the video with their own layers, so look at positions rather than event targets.
  let last = 0;
  document.addEventListener("mousemove", (e) => {
    const now = performance.now();
    if (now - last < 120) return;
    last = now;
    if (e.composedPath().includes(host)) return hideSoon();
    for (const v of document.querySelectorAll("video")) {
      const r = v.getBoundingClientRect();
      if (r.width >= 200 && r.height >= 110 && e.clientX >= r.left && e.clientX <= r.right && e.clientY >= r.top && e.clientY <= r.bottom) return show(v);
    }
  }, { passive: true, capture: true });
  addEventListener("scroll", place, { passive: true, capture: true });
  addEventListener("resize", place, { passive: true });
  document.addEventListener("click", (e) => { if (isOpen() && !e.composedPath().includes(host)) hide(); }, true);

  function note(text) {
    const d = document.createElement("div");
    d.className = "note"; d.textContent = text;
    menu.replaceChildren(d);
  }

  for (const type of ["click", "mousedown", "mouseup", "pointerdown", "pointerup", "dblclick"]) host.addEventListener(type, (e) => e.stopPropagation());
  button.addEventListener("click", async (e) => {
    if (!e.isTrusted) return;
    if (isOpen()) return menu.classList.remove("open");
    menu.classList.add("open");
    note("Looking for videos. Some sites take a few seconds…");
    const r = await ask({ type: "choices", src: video?.currentSrc });
    if (!r.ok) return note(r.error);
    if (!r.value.length) return note("No downloadable video found. Press play first. If that doesn't help, this site uses a format Downstream can't save.");
    menu.replaceChildren(...r.value.map((choice) => {
      const b = document.createElement("button"), label = document.createElement("b"), detail = document.createElement("span");
      b.className = "item"; b.type = "button"; b.disabled = !!choice.disabled;
      label.textContent = choice.label; detail.textContent = choice.detail || "";
      b.append(label, detail);
      b.addEventListener("click", async (e) => {
        if (!e.isTrusted) return;
        const sent = await ask({ type: "download", choice });
        note(sent.ok ? "Downloading in Downstream" : sent.error);
        if (sent.ok) setTimeout(hide, 1600);
      });
      return b;
    }));
  });
})();
