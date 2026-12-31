// Styleland Plus abonelik ürünlerini App Store Connect API ile kurar (idempotent: var olanı atlar, eksik olanı ekler).
// Çalıştırma: GitHub Actions → "iOS abonelik ürünleri" (gizliler: APP_STORE_CONNECT_*). Bağımlılık yok (Node 20+).
// Gizli değer ya da anahtar ASLA yazdırılmaz; günlükte yalnız ürün kimlikleri ve adım sonuçları görünür.
import crypto from "node:crypto";
import fs from "node:fs";

const APP_ID = "6850149667";
const GROUP = "Styleland Plus";
const PRODUCTS = [
  { productId: "app.styleland.social.plus.yearly", name: "Styleland Plus Yıllık", period: "ONE_YEAR", level: 1, price: "879.99",
    tr: { name: "Styleland Plus Yıllık", description: "Sınırsız Muadil Bul, deneme ve mesaj" },
    en: { name: "Styleland Plus Yearly", description: "Unlimited dupe search, try-on, messages" } },
  { productId: "app.styleland.social.plus.monthly", name: "Styleland Plus Aylık", period: "ONE_MONTH", level: 2, price: "79.99",
    tr: { name: "Styleland Plus Aylık", description: "Sınırsız Muadil Bul, deneme ve mesaj" },
    en: { name: "Styleland Plus Monthly", description: "Unlimited dupe search, try-on, messages" } },
];
const REVIEW_NOTE =
  "Styleland Plus removes the daily free limits (Dupe Finder 4/day, Virtual Try-On 5/day, 40 messages/day). " +
  "Open the app > Settings > Styleland Plus (or tap 'Plus'a geç' when a daily limit is reached). " +
  "Restore Purchases and the Terms/Privacy/EULA links are on the same screen. Demo account is in the App Review notes.";

const { APP_STORE_CONNECT_ISSUER_ID: iss, APP_STORE_CONNECT_KEY_IDENTIFIER: kid, APP_STORE_CONNECT_PRIVATE_KEY: pem } = process.env;
if (!iss || !kid || !pem) throw new Error("App Store Connect gizlileri eksik");

const b64u = (b) => Buffer.from(b).toString("base64url");
function jwt() {
  const now = Math.floor(Date.now() / 1000);
  const head = b64u(JSON.stringify({ alg: "ES256", kid, typ: "JWT" }));
  const body = b64u(JSON.stringify({ iss, iat: now, exp: now + 15 * 60, aud: "appstoreconnect-v1" }));
  const sig = crypto.sign("sha256", Buffer.from(`${head}.${body}`), { key: pem.replace(/\\n/g, "\n"), dsaEncoding: "ieee-p1363" });
  return `${head}.${body}.${b64u(sig)}`;
}

let token = jwt();
let tokenAt = Date.now();
async function api(method, path, body) {
  if (Date.now() - tokenAt > 10 * 60_000) { token = jwt(); tokenAt = Date.now(); }
  const r = await fetch(path.startsWith("http") ? path : `https://api.appstoreconnect.apple.com${path}`, {
    method,
    headers: { authorization: `Bearer ${token}`, "content-type": "application/json" },
    body: body ? JSON.stringify(body) : undefined,
  });
  const text = await r.text();
  const j = text ? JSON.parse(text) : {};
  if (!r.ok) {
    const e = new Error(`${method} ${path.split("?")[0]} → ${r.status}: ${(j.errors ?? []).map((x) => `${x.code} ${x.detail ?? x.title}`).join("; ")}`);
    e.status = r.status;
    throw e;
  }
  return j;
}
const rel = (type, id) => ({ data: { type, id } });

// 1) grup
let group = (await api("GET", `/v1/apps/${APP_ID}/subscriptionGroups?limit=50`)).data.find((g) => g.attributes.referenceName === GROUP);
if (!group) {
  group = (await api("POST", "/v1/subscriptionGroups", { data: { type: "subscriptionGroups", attributes: { referenceName: GROUP }, relationships: { app: rel("apps", APP_ID) } } })).data;
  console.log("grup oluşturuldu");
} else console.log("grup zaten var");
const gl = (await api("GET", `/v1/subscriptionGroups/${group.id}/subscriptionGroupLocalizations`)).data;
for (const locale of ["tr", "en-US"]) {
  if (gl.some((l) => l.attributes.locale === locale)) continue;
  await api("POST", "/v1/subscriptionGroupLocalizations", { data: { type: "subscriptionGroupLocalizations", attributes: { name: GROUP, locale }, relationships: { subscriptionGroup: rel("subscriptionGroups", group.id) } } });
  console.log(`grup dili eklendi: ${locale}`);
}

// ekran görüntüsü (inceleme için): iş akışı headless Chrome ile /abonelik sayfasından üretir
const shot = fs.existsSync("abonelik.png") ? fs.readFileSync("abonelik.png") : null;

const existing = (await api("GET", `/v1/subscriptionGroups/${group.id}/subscriptions?limit=50`)).data;
for (const p of PRODUCTS) {
  let sub = existing.find((s) => s.attributes.productId === p.productId);
  if (!sub) {
    sub = (await api("POST", "/v1/subscriptions", {
      data: {
        type: "subscriptions",
        attributes: { name: p.name, productId: p.productId, subscriptionPeriod: p.period, familySharable: false, groupLevel: p.level, reviewNote: REVIEW_NOTE },
        relationships: { group: rel("subscriptionGroups", group.id) },
      },
    })).data;
    console.log(`ürün oluşturuldu: ${p.productId}`);
  } else {
    await api("PATCH", `/v1/subscriptions/${sub.id}`, { data: { type: "subscriptions", id: sub.id, attributes: { reviewNote: REVIEW_NOTE } } }).catch((e) => console.log(`not güncellenemedi: ${e.message}`));
    console.log(`ürün zaten var: ${p.productId} (${sub.attributes.state})`);
  }

  // diller
  const locs = (await api("GET", `/v1/subscriptions/${sub.id}/subscriptionLocalizations`)).data;
  for (const [locale, l] of [["tr", p.tr], ["en-US", p.en]]) {
    if (locs.some((x) => x.attributes.locale === locale)) continue;
    await api("POST", "/v1/subscriptionLocalizations", { data: { type: "subscriptionLocalizations", attributes: { locale, name: l.name, description: l.description }, relationships: { subscription: rel("subscriptions", sub.id) } } });
    console.log(`  dil eklendi: ${locale}`);
  }

  // satış bölgeleri: tüm bölgeler + yeni açılanlar
  try {
    const terr = [];
    let next = "/v1/territories?limit=200";
    while (next) {
      const j = await api("GET", next);
      terr.push(...j.data.map((t) => t.id));
      next = j.links?.next ?? null;
    }
    await api("POST", "/v1/subscriptionAvailabilities", {
      data: { type: "subscriptionAvailabilities", attributes: { availableInNewTerritories: true }, relationships: { subscription: rel("subscriptions", sub.id), availableTerritories: { data: terr.map((id) => ({ type: "territories", id })) } } },
    });
    console.log(`  satış bölgeleri: ${terr.length}`);
  } catch (e) {
    console.log(`  satış bölgeleri atlandı: ${e.message}`);
  }

  // fiyat: Türkiye fiyat noktası + Apple'ın diğer bölgeler için denk fiyatları
  const trPrice = async () => {
    const j = await api("GET", `/v1/subscriptions/${sub.id}/prices?filter[territory]=TUR&include=subscriptionPricePoint&limit=50`);
    return (j.included ?? []).filter((x) => x.type === "subscriptionPricePoints").map((x) => Number(x.attributes.customerPrice));
  };
  const before = await trPrice();
  const priceChanged = !(before.length === 1 && before[0] === Number(p.price));
  if (priceChanged) {
    if (before.length) console.log(`  eski Türkiye fiyatı: ${before.join(", ")} TRY`);
    let points = [];
    let next = `/v1/subscriptions/${sub.id}/pricePoints?filter[territory]=TUR&limit=200`;
    while (next) {
      const j = await api("GET", next);
      points.push(...j.data);
      next = j.links?.next ?? null;
    }
    const want = Number(p.price);
    const tr = points.find((x) => Number(x.attributes.customerPrice) === want);
    if (!tr) {
      const near = points.map((x) => Number(x.attributes.customerPrice)).sort((a, b) => Math.abs(a - want) - Math.abs(b - want)).slice(0, 6);
      throw new Error(`Türkiye fiyat noktası yok: ${p.price} (en yakınlar: ${near.join(", ")})`);
    }
    console.log(`  Türkiye fiyatı: ${tr.attributes.customerPrice} TRY`);
    const all = [tr];
    let eq = `/v1/subscriptionPricePoints/${tr.id}/equalizations?limit=200`;
    while (eq) {
      const j = await api("GET", eq);
      all.push(...j.data);
      eq = j.links?.next ?? null;
    }
    let ok = 0;
    for (const pt of all) {
      try {
        await api("POST", "/v1/subscriptionPrices", { data: { type: "subscriptionPrices", attributes: { preserveCurrentPrice: false }, relationships: { subscription: rel("subscriptions", sub.id), subscriptionPricePoint: rel("subscriptionPricePoints", pt.id) } } });
        ok++;
      } catch (e) {
        console.log(`  fiyat atlandı: ${e.message}`);
      }
    }
    console.log(`  fiyat ayarlandı: ${ok} / ${all.length} bölge`);
    const after = await trPrice();
    console.log(`  yeni Türkiye fiyatı: ${after.join(", ")} TRY`);
    if (!after.includes(want)) throw new Error("yeni fiyat App Store'da görünmüyor");
  } else console.log("  fiyat zaten var");

  // inceleme ekran görüntüsü
  if (shot) {
    const cur = await api("GET", `/v1/subscriptions/${sub.id}/appStoreReviewScreenshot`).catch(() => ({ data: null }));
    if (cur.data && priceChanged) { // eski fiyatı gösteren görsel yenilenir
      await api("DELETE", `/v1/subscriptionAppStoreReviewScreenshots/${cur.data.id}`);
      cur.data = null;
    }
    if (!cur.data) {
      const res = (await api("POST", "/v1/subscriptionAppStoreReviewScreenshots", { data: { type: "subscriptionAppStoreReviewScreenshots", attributes: { fileName: "abonelik.png", fileSize: shot.length }, relationships: { subscription: rel("subscriptions", sub.id) } } })).data;
      for (const op of res.attributes.uploadOperations) {
        const part = shot.subarray(op.offset, op.offset + op.length);
        const h = Object.fromEntries(op.requestHeaders.map((x) => [x.name, x.value]));
        const r = await fetch(op.url, { method: op.method, headers: h, body: part });
        if (!r.ok) throw new Error(`ekran görüntüsü yüklenemedi: ${r.status}`);
      }
      await api("PATCH", `/v1/subscriptionAppStoreReviewScreenshots/${res.id}`, { data: { type: "subscriptionAppStoreReviewScreenshots", id: res.id, attributes: { uploaded: true, sourceFileChecksum: crypto.createHash("md5").update(shot).digest("hex") } } });
      console.log("  inceleme ekran görüntüsü yüklendi");
    } else console.log("  inceleme ekran görüntüsü zaten var");
  }
}

const final = (await api("GET", `/v1/subscriptionGroups/${group.id}/subscriptions?limit=50`)).data;
for (const s of final) console.log(`SONUÇ ${s.attributes.productId}: ${s.attributes.state}`);
