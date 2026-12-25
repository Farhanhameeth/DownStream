// Drives the real extension in a throwaway Chrome profile against the real app.
// Uses its own port, so a running copy of Downstream is left alone.
const PORT = "41637";
import { spawn, execFileSync } from "node:child_process"; import fs from "node:fs"; import os from "node:os"; import path from "node:path"; import { setTimeout as sleep } from "node:timers/promises";
const repo = path.resolve(import.meta.dirname, ".."), W = fs.mkdtempSync(path.join(os.tmpdir(), "dsb-")), files = path.join(W, "home/files"), shots = process.env.SHOTS;
fs.mkdirSync(files, { recursive: true }); fs.mkdirSync(path.join(W, "www"));
const ff = (...a) => execFileSync("ffmpeg", ["-v", "error", "-y", ...a]), www = path.join(W, "www");
ff("-f", "lavfi", "-i", "testsrc2=s=640x360:r=25:d=6", "-f", "lavfi", "-i", "sine=440:d=6", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac", "-movflags", "+faststart", www + "/v.mp4");
ff("-i", www + "/v.mp4", "-c", "copy", "-f", "hls", "-hls_time", "2", "-hls_playlist_type", "vod", www + "/360.m3u8");
fs.writeFileSync(www + "/master.m3u8", "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=900000,RESOLUTION=640x360\n360.m3u8\n");
const page = (title, script) => `<!doctype html><title>${title}</title><body style="margin:0;background:#eee"><video id=v muted autoplay loop width=800 height=450 src="/v.mp4"></video><p><a id=dl href="/file.zip" download style="font-size:30px">zip</a><script>${script}</script>`;
fs.writeFileSync(www + "/file.html", page("Plain Clip", ""));
fs.writeFileSync(www + "/hls.html", page("Stream Clip", "v.removeAttribute('src');fetch('/master.m3u8').then(()=>fetch('/360.m3u8'))"));
fs.writeFileSync(www + "/file.zip", Buffer.alloc(300000, 7));
const kids = [], results = []; const check = (name, ok, extra = "") => { results.push(ok); console.log(ok ? "PASS" : "FAIL", name, extra); };
try {
  kids.push(spawn("node", [repo + "/scripts/test-server.mjs", www, "41998"], { stdio: "ignore" }));
  kids.push(spawn(repo + "/dist/Downstream.app/Contents/MacOS/Downstream", { env: { ...process.env, DOWNSTREAM_HOME: W + "/home", DOWNSTREAM_PORT: PORT, DOWNSTREAM_YTDLP: repo + "/scripts/fake-yt-dlp" }, stdio: "ignore" }));
  const chrome = spawn("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", ["--headless=new", "--remote-debugging-pipe", "--enable-unsafe-extension-debugging", `--user-data-dir=${W}/profile`, "--no-first-run", "--autoplay-policy=no-user-gesture-required", "--window-size=1000,700", "about:blank"], { stdio: ["ignore", "ignore", "ignore", "pipe", "pipe"] });
  kids.push(chrome);
  let id = 0, buf = ""; const waiting = new Map();
  chrome.stdio[4].on("data", (d) => { buf += d; let i; while ((i = buf.indexOf("\0")) >= 0) { const m = JSON.parse(buf.slice(0, i)); buf = buf.slice(i + 1); const w = waiting.get(m.id); if (w) { waiting.delete(m.id); m.error ? w[1](new Error(JSON.stringify(m.error))) : w[0](m.result); } } });
  const cdp = (method, params = {}, sessionId) => new Promise((a, b) => { waiting.set(++id, [a, b]); chrome.stdio[3].write(JSON.stringify({ id, method, params, sessionId }) + "\0"); setTimeout(() => waiting.delete(id) , 20000); });
  const attach = async (targetId) => (await cdp("Target.attachToTarget", { targetId, flatten: true })).sessionId;
  const evaluate = async (s, expression) => { const r = await cdp("Runtime.evaluate", { expression, awaitPromise: true, returnByValue: true }, s); if (r.exceptionDetails) throw new Error(r.exceptionDetails.exception?.description); return r.result.value; };
  const waitFile = async (re) => { for (let i = 0; i < 100; i++) { const f = fs.readdirSync(files).find((f) => re.test(f)); if (f) return f; await sleep(100); } return null; };

  const installed = W + "/home/state/extension"; // the copy the app sets up for the user
  for (let i = 0; i < 50 && !["manifest.json", "background.js", "content.js", "popup.js", "popup.html", "icons/128.png"].every((f) => fs.existsSync(installed + "/" + f)); i++) await sleep(100);
  const bg = installed + "/background.js"; fs.writeFileSync(bg, fs.readFileSync(bg, "utf8").replace(":41537", ":" + PORT));
  const ext = (await cdp("Extensions.loadUnpacked", { path: installed })).id;
  check("extension ID matches the one the app trusts", fs.readFileSync(repo + "/Sources/DownstreamCore/LocalServer.swift", "utf8").includes(ext), ext);
  await sleep(1500);
  const { targetId } = await cdp("Target.createTarget", { url: "about:blank" }), s = await attach(targetId);
  await cdp("Page.enable", {}, s);
  const shot = async (n) => shots && fs.writeFileSync(`${shots}/${n}.png`, Buffer.from((await cdp("Page.captureScreenshot", {}, s)).data, "base64"));
  const mouse = (type, x, y) => cdp("Input.dispatchMouseEvent", { type, x, y, button: type === "mouseMoved" ? "none" : "left", clickCount: 1 }, s);
  const click = async (x, y) => { await mouse("mouseMoved", x, y); await mouse("mousePressed", x, y); await mouse("mouseReleased", x, y); };
  const viaButton = async (name) => {
    await cdp("Page.navigate", { url: `http://127.0.0.1:41998/${name}.html` }, s); await sleep(1500);
    await mouse("mouseMoved", 400, 200); await sleep(200); await mouse("mouseMoved", 402, 220); await sleep(200);
    await click(50, 26); await sleep(1200); await shot(name + "-menu"); await click(90, 72); await sleep(500); await shot(name + "-sent");
  };
  await viaButton("file"); check("video file via on-page button", await waitFile(/^Plain Clip\.mp4$/), fs.readdirSync(files).join());
  await viaButton("hls"); check("video stream via on-page button", await waitFile(/^Stream Clip\.mp4$/), fs.readdirSync(files).join());

  fs.writeFileSync(www + "/blob.html", page("Site Clip", "v.src=URL.createObjectURL(new MediaSource())"));
  await viaButton("blob"); check("video on a site with its own format goes to yt-dlp", await waitFile(/^A clip with pipe\.mp4$/), fs.readdirSync(files).join());

  const blocked = await evaluate(s, `fetch("http://127.0.0.1:${PORT}/download",{method:"POST",body:JSON.stringify({url:"http://127.0.0.1:41998/v.mp4?evil"})}).then(r=>"status "+r.status,e=>"blocked")`);
  check("ordinary web pages can't command the app", blocked === "blocked" || blocked === "status 403", blocked);

  const pt = await cdp("Target.createTarget", { url: `chrome-extension://${ext}/popup.html` }), ps = await attach(pt.targetId); await sleep(1500);
  check("popup talks to the app", /Nothing found yet/.test(await evaluate(ps, "document.body.innerText")));
  await evaluate(ps, `document.getElementById("takeOver").click()`); await sleep(300);
  await cdp("Target.activateTarget", { targetId }); 
  const at = JSON.parse(await evaluate(s, `JSON.stringify((r=>[r.x+10,r.y+10])(dl.getBoundingClientRect()))`)); await click(...at);
  check("browser downloads are taken over when enabled", await waitFile(/^file\.zip$/), fs.readdirSync(files).join());
  const bad = await evaluate(ps, `fetch("http://127.0.0.1:${PORT}/download",{method:"POST",body:JSON.stringify({url:"file:///etc/hosts"})}).then(async r=>r.status+" "+await r.text())`);
  check("non-web links are refused", bad.startsWith("422"), bad);
  if (process.env.HOLD) await sleep(Number(process.env.HOLD) * 1000);
} catch (e) { check("run", false, e.stack); }
finally { kids.forEach((k) => k.kill()); await sleep(800); fs.rmSync(W, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 }); }
process.exit(results.every(Boolean) ? 0 : 1);
