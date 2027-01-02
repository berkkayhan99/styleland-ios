// App Store incelemesine gönderme (App Store Connect API). SEND != "true" ise yalnız okur ve durumu yazar.
// Bu deponun günlükleri HERKESE AÇIKTIR: inceleme notu, demo hesabı ve gizli değerler ASLA yazdırılmaz.
import crypto from "node:crypto";
import fs from "node:fs";

const APP_ID = "6850149667";
const { APP_STORE_CONNECT_ISSUER_ID: iss, APP_STORE_CONNECT_KEY_IDENTIFIER: kid, APP_STORE_CONNECT_PRIVATE_KEY: pem, VERSION, BUILD, SEND, ONLY_SAVE } = process.env;
if (!iss || !kid || !pem) throw new Error("App Store Connect gizlileri eksik");
if (!/^\d+\.\d+\.\d+$/.test(VERSION ?? "") || !/^\d+$/.test(BUILD ?? "")) throw new Error("sürüm / yapı geçersiz");
const send = SEND === "true";
/** true: sürüm açılır, yapı ve mağaza metni kaydedilir, ama incelemeye GÖNDERİLMEZ (önce App Store Connect'te bakılır). */
const onlySave = ONLY_SAVE === "true";

const b64u = (b) => Buffer.from(b).toString("base64url");
function jwt() {
  const now = Math.floor(Date.now() / 1000);
  const x = `${b64u(JSON.stringify({ alg: "ES256", kid, typ: "JWT" }))}.${b64u(JSON.stringify({ iss, iat: now, exp: now + 900, aud: "appstoreconnect-v1" }))}`;
  return `${x}.${b64u(crypto.sign("sha256", Buffer.from(x), { key: pem.replace(/\\n/g, "\n"), dsaEncoding: "ieee-p1363" }))}`;
}
async function api(method, path, body) {
  const r = await fetch(`https://api.appstoreconnect.apple.com${path}`, {
    method,
    headers: { authorization: `Bearer ${jwt()}`, "content-type": "application/json" },
    body: body ? JSON.stringify(body) : undefined,
  });
  const text = await r.text();
  const j = text ? JSON.parse(text) : {};
  if (!r.ok) {
    const flat = (j.errors ?? []).flatMap((e) => [e, ...Object.values(e.meta?.associatedErrors ?? {}).flat()]);
    throw new Error(`${method} ${path.split("?")[0]} → ${r.status}: ${flat.map((e) => `${e.code}: ${e.detail ?? e.title}`).join(" | ")}`);
  }
  return j;
}
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const st = (v) => v.attributes.appVersionState ?? v.attributes.appStoreState;
const versions = async () => (await api("GET", `/v1/apps/${APP_ID}/appStoreVersions?filter[platform]=IOS&limit=10`)).data;
const EDITABLE = ["PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED", "REJECTED", "METADATA_REJECTED", "INVALID_BINARY"];

let list = await versions();
for (const v of list) console.log(`sürüm ${v.attributes.versionString}: ${st(v)} (yayın: ${v.attributes.releaseType})`);
const subs = (await api("GET", `/v1/reviewSubmissions?filter[app]=${APP_ID}&filter[platform]=IOS&limit=20`)).data;
for (const s of subs) console.log(`gönderim ${s.attributes.submittedDate ?? "-"}: ${s.attributes.state}`);

const build = (await api("GET", `/v1/builds?filter[app]=${APP_ID}&filter[version]=${BUILD}&filter[preReleaseVersion.version]=${VERSION}&limit=5`)).data[0];
console.log(`yapı ${VERSION} (${BUILD}): ${build ? `${build.attributes.processingState}, süresi dolmuş: ${build.attributes.expired}` : "YOK"}`);

const info = (await api("GET", `/v1/apps/${APP_ID}/appInfos?limit=5`)).data;
for (const i of info) {
  const a = await api("GET", `/v1/appInfos/${i.id}/ageRatingDeclaration`).catch(() => null);
  console.log(`yaş derecesi ${i.attributes.appStoreAgeRating} (${i.attributes.state ?? i.attributes.appStoreState})`);
  if (a?.data) console.log(`  beyan: ${Object.entries(a.data.attributes).filter(([, x]) => x !== null && x !== "NONE" && x !== false).map(([k, x]) => `${k}=${x}`).join(", ")}`);
}

let v = list.find((x) => EDITABLE.includes(st(x)) || ["WAITING_FOR_REVIEW", "IN_REVIEW"].includes(st(x)));
if (v) {
  const d = await api("GET", `/v1/appStoreVersions/${v.id}/appStoreReviewDetail`).catch(() => null);
  console.log(`inceleme bilgisi: not ${d?.data?.attributes.notes?.length ?? 0} karakter, demo hesap ${d?.data?.attributes.demoAccountRequired ? "var" : "yok"}`);
}
// Mağaza metni (herkese açık bilgi): ad, alt başlık, anahtar kelimeler
{
  const safe = async (f) => { try { await f(); } catch (e) { console.log("mağaza metni:", e.message); } };
  await safe(async () => {
    for (const i of info) {
      const ls = (await api("GET", `/v1/appInfos/${i.id}/appInfoLocalizations?limit=50`)).data;
      for (const l of ls) console.log(`uygulama bilgisi (${i.attributes.state ?? i.attributes.appStoreState}) ${l.attributes.locale}: ad "${l.attributes.name ?? ""}", alt başlık "${l.attributes.subtitle ?? ""}"`);
    }
    for (const x of list.slice(0, 2)) {
      const ls = (await api("GET", `/v1/appStoreVersions/${x.id}/appStoreVersionLocalizations?limit=50`)).data;
      for (const l of ls) console.log(`sürüm ${x.attributes.versionString} ${l.attributes.locale}: anahtar kelimeler "${l.attributes.keywords ?? ""}"`);
    }
  });
}
// TestFlight: hangi yapı kimlere açık, kurulum sayıları (kişi adı / e-posta yazdırılmaz)
if (!send) {
  const safe = async (f) => { try { await f(); } catch (e) { console.log("testflight:", e.message); } };
  await safe(async () => {
    const groups = (await api("GET", `/v1/apps/${APP_ID}/betaGroups?limit=20`)).data;
    for (const g of groups) {
      const n = (await api("GET", `/v1/betaGroups/${g.id}/relationships/betaTesters?limit=200`)).data.length;
      const bs = (await api("GET", `/v1/betaGroups/${g.id}/builds?limit=50&fields[builds]=version`)).data.map((b) => b.attributes.version);
      console.log(`test grubu (${g.attributes.isInternalGroup ? "iç" : "dış"}): ${n} kişi, tüm yapılar: ${g.attributes.hasAccessToAllBuilds}, yapılar: ${bs.join(",")}`);
    }
  });
  await safe(async () => {
    const r = await api("GET", `/v1/builds?filter[app]=${APP_ID}&sort=-uploadedDate&limit=12&include=preReleaseVersion,buildBetaDetail`);
    const inc = new Map((r.included ?? []).map((x) => [x.type + x.id, x.attributes]));
    for (const b of r.data) {
      const pv = inc.get("preReleaseVersions" + b.relationships.preReleaseVersion?.data?.id)?.version;
      const bd = inc.get("buildBetaDetails" + b.relationships.buildBetaDetail?.data?.id);
      const m = await api("GET", `/v1/builds/${b.id}/metrics/betaBuildUsages`).catch(() => null);
      const p = m?.data?.[0]?.dataPoints?.[0]?.values ?? {};
      console.log(`yapı ${pv} (${b.attributes.version}) ${b.attributes.uploadedDate}: ${b.attributes.processingState}, iç: ${bd?.internalBuildState}, dış: ${bd?.externalBuildState}, kurulum ${p.installCount ?? "?"}, oturum ${p.sessionCount ?? "?"}`);
    }
  });
}
if (!send) {
  console.log("YALNIZ OKUMA: hiçbir şey değiştirilmedi");
  process.exit(0);
}

if (!build || build.attributes.processingState !== "VALID" || build.attributes.expired) throw new Error("yapı hazır değil");
if (!v) {
  // önceki sürüm yayında: yeni sürüm açılır (Apple ekran görüntülerini, açıklamayı ve inceleme bilgisini öncekinden taşır)
  if (list.some((x) => x.attributes.versionString === VERSION)) throw new Error("bu sürüm zaten var ama düzenlenemiyor: elle karar gerekli");
  v = (await api("POST", "/v1/appStoreVersions", {
    data: { type: "appStoreVersions", attributes: { platform: "IOS", versionString: VERSION, releaseType: "AFTER_APPROVAL" }, relationships: { app: { data: { type: "apps", id: APP_ID } } } },
  })).data;
  console.log(`yeni sürüm açıldı: ${VERSION}`);
}
if (st(v) === "IN_REVIEW") throw new Error("Apple şu an sürümü inceliyor: geri çekilmedi, elle karar gerekli");

// 1) incelemedeki gönderimi geri çek
if (st(v) === "WAITING_FOR_REVIEW") {
  for (const s of subs.filter((x) => x.attributes.state === "WAITING_FOR_REVIEW")) {
    await api("PATCH", `/v1/reviewSubmissions/${s.id}`, { data: { type: "reviewSubmissions", id: s.id, attributes: { canceled: true } } });
    console.log("incelemedeki gönderim geri çekildi");
  }
  for (let i = 0; i < 40 && !EDITABLE.includes(st(v)); i++) {
    await sleep(15_000);
    v = (await versions()).find((x) => x.id === v.id);
  }
  console.log(`sürüm durumu: ${st(v)}`);
  if (!EDITABLE.includes(st(v))) throw new Error("sürüm düzenlenebilir hale gelmedi");
}

// 2) sürüm adı ve yapı
if (v.attributes.versionString !== VERSION) {
  await api("PATCH", `/v1/appStoreVersions/${v.id}`, { data: { type: "appStoreVersions", id: v.id, attributes: { versionString: VERSION } } });
  console.log(`sürüm adı: ${VERSION}`);
}
await api("PATCH", `/v1/appStoreVersions/${v.id}/relationships/build`, { data: { type: "builds", id: build.id } });
console.log(`yapı bağlandı: ${BUILD}`);

// 2b) "Bu sürümdeki yenilikler" (ilk sürümde alan yoktur; güncellemede zorunlu)
const NEWS = {
  tr: "• Paylaş menüsünde Styleland: bir mağazada ya da Safari'de Paylaş'a, sonra Styleland'e dokun, ürün sepetinde açılsın.\n• Hata düzeltmeleri ve iyileştirmeler.",
  en: "• Styleland in the share menu: tap Share in a store app or Safari, choose Styleland and the item opens in your cart.\n• Bug fixes and improvements.",
};
const locs = (await api("GET", `/v1/appStoreVersions/${v.id}/appStoreVersionLocalizations?limit=50`)).data;
if (!locs.length) throw new Error("sürümün mağaza metni yok");
for (const l of locs) {
  await api("PATCH", `/v1/appStoreVersionLocalizations/${l.id}`, { data: { type: "appStoreVersionLocalizations", id: l.id, attributes: { whatsNew: l.attributes.locale.startsWith("tr") ? NEWS.tr : NEWS.en } } });
  const sets = (await api("GET", `/v1/appStoreVersionLocalizations/${l.id}/appScreenshotSets?limit=20`)).data.length;
  console.log(`metin ${l.attributes.locale}: açıklama ${l.attributes.description?.length ?? 0} karakter, ekran görüntüsü grubu ${sets}, yenilikler yazıldı`);
}

// 2c) ASO (Türkçe): alt başlık uygulama bilgisinde, anahtar kelimeler sürüm metninde. Yalnız yeni sürümle değişir.
const ASO_TR = {
  subtitle: "Ne Giysem? Muadil, Sanal Kabin",
  keywords: "dolap,önerisi,stil,asistanı,yapay,zeka,kıyafet,deneme,outfit,moda,benzer,ucuz,giyim,stilist,ootd",
};
if ([...ASO_TR.subtitle].length > 30 || [...ASO_TR.keywords].length > 100) throw new Error("ASO metni sınırı aşıyor");
for (const l of locs.filter((x) => x.attributes.locale.startsWith("tr"))) {
  await api("PATCH", `/v1/appStoreVersionLocalizations/${l.id}`, { data: { type: "appStoreVersionLocalizations", id: l.id, attributes: { keywords: ASO_TR.keywords } } });
  console.log(`anahtar kelimeler ${l.attributes.locale}: ${ASO_TR.keywords}`);
}
// yeni sürüm açılınca Apple düzenlenebilir uygulama bilgisini birkaç saniye içinde oluşturur
let openInfo;
for (let i = 0; i < 8 && !openInfo; i++) {
  if (i) await sleep(10_000);
  const infos = (await api("GET", `/v1/apps/${APP_ID}/appInfos?limit=5`)).data;
  openInfo = infos.find((x) => (x.attributes.state ?? x.attributes.appStoreState) === "PREPARE_FOR_SUBMISSION");
}
if (!openInfo) throw new Error("düzenlenebilir uygulama bilgisi yok: alt başlık yazılamadı");
for (const l of (await api("GET", `/v1/appInfos/${openInfo.id}/appInfoLocalizations?limit=50`)).data.filter((x) => x.attributes.locale.startsWith("tr"))) {
  await api("PATCH", `/v1/appInfoLocalizations/${l.id}`, { data: { type: "appInfoLocalizations", id: l.id, attributes: { subtitle: ASO_TR.subtitle } } });
  console.log(`alt başlık ${l.attributes.locale}: ${ASO_TR.subtitle}`);
}

// 2d) İngilizce mağaza sayfası (en-GB: Türkiye dahil çoğu ülkede ikinci mağaza dili, anahtar kelimeleri orada da aranır).
// Ekran görüntüleri magaza-en/ klasöründen yüklenir (aşağıda).
const EN = {
  "name": "Styleland: Closet & Outfits",
  "subtitle": "Dupe Finder & Virtual Try-On",
  "keywords": "wardrobe,planner,stylist,fashion,style,clothes,fitting,room,ootd,lookbook,capsule,weather,ai,similar",
  "description": "Don't know what to wear? Styleland is an AI style assistant that builds outfits from the clothes you already own and finds similar, cheaper versions of the pieces you love.\n\nMY CLOSET\nSnap your clothes. Styleland detects type and colour automatically and sorts them into categories. See what you wear most and least.\n\nSURPRISE ME\nReady-to-wear outfits from your own closet, matched to today's weather and your style. Save any look with one tap.\n\nFIND A DUPE\nUpload a photo or paste a product link. Styleland analyses type, colour, cut and texture, then finds similar items from different brands, including cheaper ones.\n\nTRY IT ON\nAdd a full-length photo and see how a piece looks on you.\n\nSTYLE IT BEFORE YOU BUY\nDoes that item really fit your wardrobe? Snap it or paste its link.\n- Get 3-5 outfits built from your closet.\n- See a Closet Match Score.\n- Learn which pieces are missing.\n\nCOMMUNITY\nShare outfits, follow inspiring closets and discover new pieces through tagged posts.\n\nPRIVACY\n- No ads and no tracking cookies.\n- Dupe-search photos are never stored.\n- Delete your account any time from inside the app.\n\nLanguages: English, Türkçe, Deutsch, Français, Español, Русский, العربية."
};
if ([...EN.name].length > 30 || [...EN.subtitle].length > 30 || [...EN.keywords].length > 100) throw new Error("İngilizce mağaza metni sınırı aşıyor");
{
  const LOC = "en-GB";
  const upsert = async (type, parentType, parentId, list, attributes) => {
    const old = list.find((x) => x.attributes.locale === LOC);
    if (old) return api("PATCH", `/v1/${type}/${old.id}`, { data: { type, id: old.id, attributes } });
    return api("POST", `/v1/${type}`, { data: { type, attributes: { locale: LOC, ...attributes }, relationships: { [parentType === "appInfos" ? "appInfo" : "appStoreVersion"]: { data: { type: parentType, id: parentId } } } } });
  };
  const trOf = (ls) => ls.find((x) => x.attributes.locale.startsWith("tr"))?.attributes ?? {};
  const infoLocs = async () => (await api("GET", `/v1/appInfos/${openInfo.id}/appInfoLocalizations?limit=50`)).data;
  const privacyPolicyUrl = trOf(await infoLocs()).privacyPolicyUrl;
  await upsert("appInfoLocalizations", "appInfos", openInfo.id, await infoLocs(), { name: EN.name, subtitle: EN.subtitle, ...(privacyPolicyUrl ? { privacyPolicyUrl } : {}) });
  // bir dil eklenince Apple diğer kaydı kendisi açabilir: liste yeniden okunur
  const verLocs = (await api("GET", `/v1/appStoreVersions/${v.id}/appStoreVersionLocalizations?limit=50`)).data;
  const { supportUrl, marketingUrl } = trOf(verLocs);
  await upsert("appStoreVersionLocalizations", "appStoreVersions", v.id, verLocs, { description: EN.description, keywords: EN.keywords, whatsNew: NEWS.en, ...(supportUrl ? { supportUrl } : {}), ...(marketingUrl ? { marketingUrl } : {}) });
  await enShots(v.id, LOC);
  console.log(`İngilizce mağaza sayfası: "${EN.name}", "${EN.subtitle}", anahtar kelimeler ${EN.keywords}`);
}

/** İngilizce ekran görüntüleri: Türkçe sayfadaki ekran boyutu grubuna, dosya adı sırasıyla. Aynı dosyalar zaten varsa dokunmaz. */
async function enShots(versionId, locale) {
  const dir = new URL("../magaza-en/", import.meta.url);
  const files = fs.existsSync(dir) ? fs.readdirSync(dir).filter((x) => /\.png$/.test(x)).sort() : [];
  if (!files.length) throw new Error("magaza-en/ boş: İngilizce ekran görüntüsü yok");
  const ls = (await api("GET", `/v1/appStoreVersions/${versionId}/appStoreVersionLocalizations?limit=50`)).data;
  const setsOf = async (l) => (await api("GET", `/v1/appStoreVersionLocalizations/${l.id}/appScreenshotSets?limit=20`)).data;
  const en = ls.find((x) => x.attributes.locale === locale), tr = ls.find((x) => x.attributes.locale.startsWith("tr"));
  const type = (await setsOf(tr)).map((x) => x.attributes.screenshotDisplayType).find((t) => t === "APP_IPHONE_61") ?? "APP_IPHONE_61";
  let set = (await setsOf(en)).find((x) => x.attributes.screenshotDisplayType === type);
  if (!set) set = (await api("POST", "/v1/appScreenshotSets", { data: { type: "appScreenshotSets", attributes: { screenshotDisplayType: type }, relationships: { appStoreVersionLocalization: { data: { type: "appStoreVersionLocalizations", id: en.id } } } } })).data;
  const shots = async () => (await api("GET", `/v1/appScreenshotSets/${set.id}/appScreenshots?limit=20`)).data;
  const have = new Set((await shots()).map((x) => x.attributes.fileName));
  for (const name of files.filter((x) => !have.has(x))) {
    const buf = fs.readFileSync(new URL(name, dir));
    const r = (await api("POST", "/v1/appScreenshots", { data: { type: "appScreenshots", attributes: { fileName: name, fileSize: buf.length }, relationships: { appScreenshotSet: { data: { type: "appScreenshotSets", id: set.id } } } } })).data;
    for (const op of r.attributes.uploadOperations) {
      const u = await fetch(op.url, { method: op.method, headers: Object.fromEntries(op.requestHeaders.map((h) => [h.name, h.value])), body: buf.subarray(op.offset, op.offset + op.length) });
      if (!u.ok) throw new Error(`ekran görüntüsü yüklenemedi: ${name} → ${u.status}`);
    }
    await api("PATCH", `/v1/appScreenshots/${r.id}`, { data: { type: "appScreenshots", id: r.id, attributes: { uploaded: true, sourceFileChecksum: crypto.createHash("md5").update(buf).digest("hex") } } });
  }
  let all = [];
  for (let i = 0; i < 20; i++) {
    all = await shots();
    const bad = all.find((x) => x.attributes.assetDeliveryState?.state === "FAILED");
    if (bad) throw new Error(`ekran görüntüsü reddedildi: ${bad.attributes.fileName} ${(bad.attributes.assetDeliveryState.errors ?? []).map((e) => e.code).join(",")}`);
    if (all.every((x) => x.attributes.assetDeliveryState?.state === "COMPLETE")) break;
    await sleep(6_000);
  }
  if (!all.every((x) => x.attributes.assetDeliveryState?.state === "COMPLETE")) throw new Error("ekran görüntüleri işlenmedi");
  console.log(`İngilizce ekran görüntüleri (${type}): ${all.map((x) => x.attributes.fileName).join(", ")}`);
}

// 3) inceleme notuna ek (içerik yazdırılmaz)
const NOTE = `\n\nVersion ${VERSION}: Messages now include one-to-one voice calls (phone icon in a chat); the microphone is used only during a call and nothing is recorded. Push notifications for messages, comments and calls are optional and asked once. Safety: posts, comments, stories, messages, profiles and AI try-on results can be reported in the app (Şikâyet et); accounts can be blocked from the profile or the chat; reports are reviewed within 24 hours. Child safety standards: https://styleland.com.tr/cocuk-guvenligi. AI features ask for permission before the first photo is sent. AI features and messages have a free daily limit that resets at midnight (Turkey time). There is no paid content, purchase or subscription in this version and no purchase code in the binary.`;
const det = (await api("GET", `/v1/appStoreVersions/${v.id}/appStoreReviewDetail`)).data;
if (det && !(det.attributes.notes ?? "").includes("no purchase code in the binary")) {
  const notes = (det.attributes.notes ?? "") + NOTE;
  if (notes.length > 4000) throw new Error("inceleme notu 4000 karakteri aşıyor");
  await api("PATCH", `/v1/appStoreReviewDetails/${det.id}`, { data: { type: "appStoreReviewDetails", id: det.id, attributes: { notes } } });
  console.log("inceleme notu güncellendi");
}

const CALLS = `\n\nVersion ${VERSION}: one-to-one voice calls now use CallKit and PushKit. A VoIP push is sent only when another user calls, and every VoIP push is reported to CallKit as an incoming call. Background modes "audio" and "voip" are used only for these calls. CallKit is not used when the device region is China. To test: sign in on two devices with two accounts that have a chat, open the chat and tap the phone icon. Calls are audio only and are not recorded.`;
const det2 = (await api("GET", `/v1/appStoreVersions/${v.id}/appStoreReviewDetail`)).data;
if (!det2 || !det2.attributes.demoAccountRequired || !det2.attributes.demoAccountName || !det2.attributes.contactEmail) throw new Error("inceleme bilgisi (iletişim / demo hesap) eksik: gönderilmedi");
if (!(det2.attributes.notes ?? "").includes("CallKit and PushKit")) {
  const notes = (det2.attributes.notes ?? "") + CALLS;
  if (notes.length > 4000) throw new Error("inceleme notu 4000 karakteri aşıyor");
  await api("PATCH", `/v1/appStoreReviewDetails/${det2.id}`, { data: { type: "appStoreReviewDetails", id: det2.id, attributes: { notes } } });
  console.log("inceleme notuna arama açıklaması eklendi");
}

// reklam kitaplığı pakette ama kapalı: Apple'a açıkça yazılır (gizli / uyuyan özellik sayılmasın, kural 2.3.1)
const ADS = `\n\nVersion ${VERSION}: the binary includes the Google Mobile Ads SDK, but ads are currently turned off: the SDK is not started and no ad is requested or shown. We plan to turn on one small, non-personalized banner on the Explore and Similar Products result screens later, after updating the App Privacy answers. There is no tracking and no App Tracking Transparency prompt.`;
const det3 = (await api("GET", `/v1/appStoreVersions/${v.id}/appStoreReviewDetail`)).data;
if (!(det3.attributes.notes ?? "").includes("Google Mobile Ads SDK")) {
  // cihazda önizleme kaldırıldı: eski cümle nottan çıkar
  const notes = (det3.attributes.notes ?? "").replace("; when the AI service is busy, try-on shows a quick on-device preview instead", "") + ADS;
  if (notes.length > 4000) throw new Error("inceleme notu 4000 karakteri aşıyor");
  await api("PATCH", `/v1/appStoreReviewDetails/${det3.id}`, { data: { type: "appStoreReviewDetails", id: det3.id, attributes: { notes } } });
  console.log("inceleme notuna reklam kitaplığı açıklaması eklendi");
}

if (onlySave) {
  console.log("KAYDEDİLDİ, GÖNDERİLMEDİ: sürüm App Store Connect'te 'Gönderime hazırlanıyor' durumunda");
  process.exit(0);
}

// 4) gönder (yalnız uygulama sürümü; abonelik ürünleri eklenmez)
let sub = (await api("GET", `/v1/reviewSubmissions?filter[app]=${APP_ID}&filter[platform]=IOS&filter[state]=READY_FOR_REVIEW&limit=5`)).data[0];
if (!sub) sub = (await api("POST", "/v1/reviewSubmissions", { data: { type: "reviewSubmissions", attributes: { platform: "IOS" }, relationships: { app: { data: { type: "apps", id: APP_ID } } } } })).data;
const items = (await api("GET", `/v1/reviewSubmissions/${sub.id}/items?limit=20`)).data;
if (!items.length) await api("POST", "/v1/reviewSubmissionItems", { data: { type: "reviewSubmissionItems", relationships: { reviewSubmission: { data: { type: "reviewSubmissions", id: sub.id } }, appStoreVersion: { data: { type: "appStoreVersions", id: v.id } } } } });
await api("PATCH", `/v1/reviewSubmissions/${sub.id}`, { data: { type: "reviewSubmissions", id: sub.id, attributes: { submitted: true } } });
await sleep(10_000);
list = await versions();
for (const x of list) console.log(`SONUÇ sürüm ${x.attributes.versionString}: ${st(x)}`);
