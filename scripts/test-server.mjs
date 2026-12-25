// A deliberately awkward web server for the end-to-end tests: node test-server.mjs <media folder> <port>
import http from "node:http"; import fs from "node:fs"; import path from "node:path"; import crypto from "node:crypto";
const [root, port] = [path.resolve(process.argv[2]), Number(process.argv[3])];
const big = Buffer.alloc(24 << 20); for (let i = 0; i < big.length; i += 32) crypto.createHash("sha256").update(String(i)).digest().copy(big, i);
const big2 = Buffer.from(big).reverse();
const stats = {}; const hits = {};
const types = { ".m3u8": "application/vnd.apple.mpegurl", ".mpd": "application/dash+xml", ".mp4": "video/mp4", ".html": "text/html", ".ts": "video/mp2t", ".m4s": "video/iso.segment" };
function range(req, size) { const m = /bytes=(\d+)-(\d*)/.exec(req.headers.range || ""); return m ? [Number(m[1]), m[2] ? Math.min(Number(m[2]), size - 1) : size - 1] : null; }
function slow(res, buf, rate) { let p = 0; const t = setInterval(() => { if (res.destroyed) return clearInterval(t); res.write(buf.subarray(p, p += rate / 20)); if (p >= buf.length) { clearInterval(t); res.end(); } }, 50); }
http.createServer((req, res) => {
  const u = new URL(req.url, "http://x"), p = u.pathname, n = hits[p] = (hits[p] || 0) + 1;
  const s = stats[p] ||= { now: 0, max: 0 }; s.now++; s.max = Math.max(s.max, s.now); res.on("close", () => s.now--);
  const send = (buf, { ranges = true, rate = 0, etag = '"a"', head = {} } = {}) => {
    const r = ranges && range(req, buf.length), h = { "content-type": "application/octet-stream", etag, ...head };
    const body = r ? buf.subarray(r[0], r[1] + 1) : buf;
    res.writeHead(r ? 206 : 200, { ...h, "content-length": body.length, ...(r && { "content-range": `bytes ${r[0]}-${r[1]}/${buf.length}` }) });
    rate ? slow(res, body, rate) : res.end(body);
  };
  if (p === "/page") { res.writeHead(200, { "content-type": "text/html" }); return res.end("<p>hi"); }
  if (p === "/stats") return res.end(JSON.stringify(stats));
  if (p === "/big.bin") return send(big, { rate: 4 << 20 });
  if (p === "/noranges.bin") return send(big, { ranges: false });
  if (p === "/unknown.bin") { res.writeHead(200, { "content-type": "application/octet-stream" }); res.write(big.subarray(0, 5 << 20)); return setTimeout(() => res.end(big.subarray(5 << 20)), 50); }
  if (p === "/limited.bin") return s.now > 2 ? (res.writeHead(503), res.end()) : send(big, { rate: 16 << 20 });
  if (p === "/flaky.bin") { const r = range(req, big.length); res.writeHead(206, { "content-type": "application/octet-stream", "content-length": r[1] - r[0] + 1, "content-range": `bytes ${r[0]}-${r[1]}/${big.length}` }); res.write(big.subarray(r[0], Math.min(r[1] + 1, r[0] + (2 << 20)))); return setTimeout(() => res.destroy(), 60); }
  if (p === "/changing.bin") return n === 1 ? send(big, { etag: '"a"', rate: 4 << 20 }) : send(big2, { etag: '"b"' });
  if (p === "/named") return send(big.subarray(0, 1000), { head: { "content-disposition": 'attachment; filename="../report 1.pdf"' } });
  if (p === "/empty.bin") return send(Buffer.alloc(0), { ranges: false });
  if (p === "/cookie.bin") return req.headers.cookie === "s=1" && req.headers.referer === "https://site.test/" ? send(big.subarray(0, 5000)) : (res.writeHead(403), res.end());
  if (p === "/hop") { res.writeHead(302, { location: `http://localhost:${port}/leak.bin` }); return res.end(); }
  if (p === "/leak.bin") return req.headers.cookie ? (res.writeHead(403), res.end()) : send(big.subarray(0, 5000));
  const f = path.join(root, path.normalize(p));
  if (!f.startsWith(root) || !fs.existsSync(f) || fs.statSync(f).isDirectory()) { res.writeHead(404); return res.end(); }
  if (/seg.*3\.(ts|m4s)$/.test(p) && n === 1) { res.writeHead(500); return res.end(); } // one hiccup per stream
  send(fs.readFileSync(f), { head: { "content-type": types[path.extname(f)] || "application/octet-stream" } });
}).listen(port, () => console.log("ready"));
