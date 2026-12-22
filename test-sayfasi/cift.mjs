// Simülatördeki uygulamanın yerel arama motoru (CallEngine.swift) ↔ Chrome'daki gerçek web istemcisi. Yalnız yerel; canlı
// siteye bağlanmaz. Basit aktarıcı, gerçek hattın ileti düzenini taklit eder.
//   node test-sayfasi/cift.mjs <cift.html> <rapor> <port> <ara|gelen>
import http from "node:http"; import fs from "node:fs"; import crypto from "node:crypto";
import { WebSocketServer } from "ws"; import { chromium } from "playwright-core";
const [html, out, port, yon] = process.argv.slice(2);
const t0 = Date.now();
const say = (...x) => { console.log(...x); fs.appendFileSync(out, ((Date.now() - t0) / 1000).toFixed(1).padStart(6) + " " + x.join(" ") + "\n"); };
const peers = { a: { id: "a", username: "ayse", name: "Ayşe" }, b: { id: "b", username: "bora", name: "Bora" } };
const socks = { a: new Set(), b: new Set() }; let call = null; const own = {}, uygulamaSes = {};
const push = (u, m, only) => { for (const s of socks[u]) if (!only || s === only) s.send(JSON.stringify(m)); };
const read = (r) => new Promise((ok) => { let s = ""; r.on("data", (d) => (s += d)); r.on("end", () => ok(s ? JSON.parse(s) : {})); });
const srv = http.createServer(async (q, a) => {
  const u = new URL(q.url, "http://x"), /* uygulamanın kendi isteği (CallEngine): canlıda oturum çerezi, burada hep "a" */ me = u.searchParams.get("me") ?? "a", send = (d) => { a.setHeader("content-type", "application/json"); a.end(JSON.stringify(d)); };
  if (u.pathname === "/") { a.setHeader("content-type", "text/html; charset=utf-8"); return a.end(fs.readFileSync(html)); }
  if (u.pathname === "/api/calls" && q.method === "GET") return send({ token: me, socket: "/api/call-socket", ice: [] });
  if (u.pathname === "/api/calls") {
    const to = me === "a" ? "b" : "a", id = crypto.randomUUID(), at = Date.now();
    call = { id, from: me, to, at }; delete own.a; delete own.b;
    push(to, { t: "incoming", call: { id, conv: "c1", peer: peers[me], at } });
    return send({ call: { id, conv: "c1", peer: peers[to], at }, logToken: "t" });
  }
  if (u.pathname === "/api/calls/log") { const b = await read(q); say("kayıt:", b.outcome); return send({}); }
  if (u.pathname === "/ses") { Object.assign(uygulamaSes, await read(q)); say("uygulama ses:", JSON.stringify(uygulamaSes)); return send({}); }
  if (u.pathname === "/rapor") { say("uygulama:", JSON.stringify(await read(q))); return send({}); }
  a.statusCode = 404; a.end();
});
new WebSocketServer({ server: srv, path: "/api/call-socket" }).on("connection", (ws, q) => {
  const u = new URL(q.url, "http://x").searchParams.get("t"), o = u === "a" ? "b" : "a";
  socks[u].add(ws); ws.on("close", () => socks[u].delete(ws)); ws.send(JSON.stringify({ t: "hello" }));
  // gerçek hat gibi: çalan arama sonradan bağlanana da iletilir
  if (call?.to === u && !call.done) ws.send(JSON.stringify({ t: "incoming", call: { id: call.id, conv: "c1", peer: peers[call.from], at: call.at } }));
  ws.on("message", (d) => {
    const s = String(d); if (s === "ping") return ws.send("pong");
    const m = JSON.parse(s); if (!call || m.id !== call.id) return;
    if (m.t !== "ice") say("ileti", u, m.t);
    if (m.t === "bind") { if (u === call.from) own[u] = ws; return; }
    if (/^(accept|decline|end)$/.test(m.t)) call.done = true;
    if (m.t === "accept") { own[u] = ws; return push(o, { t: "accepted", id: m.id }, own[o]); }
    if (m.t === "decline") return push(o, { t: "end", id: m.id, r: "declined" });
    if (m.t === "end") return push(o, { t: "end", id: m.id, r: "hangup" });
    push(o, m, own[o]);
  });
});
await new Promise((r) => srv.listen(Number(port), r));
const br = await chromium.launch({ channel: "chrome", args: ["--use-fake-device-for-media-stream", "--use-fake-ui-for-media-stream", "--autoplay-policy=no-user-gesture-required", "--disable-features=WebRtcHideLocalIpsWithMdns"] });
const p = await (await br.newContext({ permissions: ["microphone"] })).newPage();
await p.goto(`http://localhost:${port}/?me=b`); await p.waitForFunction(() => window.__v?.().ready);
say("hazır", yon);
let ok = false;
try {
  const faz = (f, t) => p.waitForFunction((f) => window.__v().phase === f, f, { timeout: t, polling: 250 });
  const bas = (ad) => p.evaluate((ad) => document.querySelector(`[role=dialog] button[aria-label="${ad}"]`).click(), ad);
  if (yon === "ara") { await faz("incoming", 120000); say("Chrome çalıyor"); await new Promise((r) => setTimeout(r, 500)); await bas("Aç"); }
  else { for (let i = 0; i < 120 && !socks.a.size; i++) await new Promise((r) => setTimeout(r, 1000)); await p.evaluate(() => window.__ara("a")); say("Chrome arıyor"); }
  await faz("active", 60000); say("BAĞLANDI");
  // arama açıkken ölç: kapandıktan sonra sayaç okunamaz
  let paket = 0;
  for (let i = 0; i < 15 && !(paket >= 50 && uygulamaSes.gelen > 0); i++) {
    await new Promise((r) => setTimeout(r, 1000));
    if ((await p.evaluate(() => window.__v().phase)) !== "active") break;
    paket = Math.max(paket, await p.evaluate(() => window.__ses()));
  }
  say("uygulamadan Chrome'a gelen ses paketi:", paket);
  say("Chrome'dan uygulamaya gelen ses paketi:", uygulamaSes.gelen ?? "bilinmiyor", "mikrofon:", uygulamaSes.mikrofon ?? "bilinmiyor");
  if (yon === "ara") await p.waitForFunction(() => ["ended", "idle"].includes(window.__v().phase), null, { timeout: 60000, polling: 250 }); else { await bas("Kapat"); await new Promise((r) => setTimeout(r, 3000)); }
  // mikrofonu olmayan derleme makinesinde giden ses ölçülemez; o durum raporda açıkça yazar
  ok = (uygulamaSes.gelen ?? 0) > 0 && (paket > 0 || uygulamaSes.mikrofon === false);
  if (!ok) say("HATA ses akmadı");
  else if (!paket) say("UYARI makinede mikrofon yok, uygulamadan giden ses doğrulanmadı");
} catch (e) { say("HATA", String(e.message).split("\n")[0], await p.evaluate(() => JSON.stringify(window.__v()))); }
say(ok ? "SONUÇ geçti" : "SONUÇ kaldı", yon);
await br.close(); process.exit(ok ? 0 : 1);
