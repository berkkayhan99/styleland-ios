// Arama ekranı test sunucusu: test-sayfasi/arama.html dosyasını verir, sayfanın raporunu dosyaya yazar.
import http from "node:http"; import fs from "node:fs";
const [html, out, port = "8099"] = process.argv.slice(2);
http.createServer((q, a) => {
  if (q.method === "POST") { let b = ""; q.on("data", (d) => (b += d)); q.on("end", () => { fs.appendFileSync(out, b + "\n"); a.end("ok"); }); return; }
  a.setHeader("content-type", "text/html; charset=utf-8"); a.end(fs.readFileSync(html));
}).listen(Number(port), () => console.log("hazir", port));