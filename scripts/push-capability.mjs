// App ID'de "Push Notifications" yetkisini açar (idempotent). Yetki yoksa aps-environment ile imzalama başarısız olur.
// Yetki yeni açıldıysa eski App Store profilleri geçersizleşir; imzalama adımı (--create) yenisini üretir.
// Çalıştırma: mobile-ios.yml → ios-release. Gizli değer yazdırılmaz (bu deponun günlükleri herkese açık).
import crypto from "node:crypto";

const { APP_STORE_CONNECT_ISSUER_ID: iss, APP_STORE_CONNECT_KEY_IDENTIFIER: kid, APP_STORE_CONNECT_PRIVATE_KEY: pem, BUNDLE_ID } = process.env;
if (!iss || !kid || !pem || !BUNDLE_ID) throw new Error("App Store Connect gizlileri eksik");
const b64u = (b) => Buffer.from(b).toString("base64url");
const now = Math.floor(Date.now() / 1000);
const unsigned = `${b64u(JSON.stringify({ alg: "ES256", kid, typ: "JWT" }))}.${b64u(JSON.stringify({ iss, iat: now, exp: now + 600, aud: "appstoreconnect-v1" }))}`;
const token = `${unsigned}.${b64u(crypto.sign("sha256", Buffer.from(unsigned), { key: pem.replace(/\\n/g, "\n"), dsaEncoding: "ieee-p1363" }))}`;

async function api(method, path, body) {
  const r = await fetch(`https://api.appstoreconnect.apple.com${path}`, {
    method,
    headers: { authorization: `Bearer ${token}`, "content-type": "application/json" },
    body: body ? JSON.stringify(body) : undefined,
  });
  const j = await r.json().catch(() => ({}));
  if (!r.ok) throw new Error(`${method} ${path.split("?")[0]} → ${r.status} ${(j.errors ?? []).map((e) => e.code).join(", ")}`);
  return j;
}

const bundle = (await api("GET", `/v1/bundleIds?filter[identifier]=${BUNDLE_ID}&limit=50`)).data.find((b) => b.attributes.identifier === BUNDLE_ID);
if (!bundle) throw new Error("App ID bulunamadı");
const caps = (await api("GET", `/v1/bundleIds/${bundle.id}/bundleIdCapabilities`)).data;
if (caps.some((c) => c.attributes.capabilityType === "PUSH_NOTIFICATIONS")) console.log("Bildirim yetkisi zaten açık");
else {
  await api("POST", "/v1/bundleIdCapabilities", {
    data: { type: "bundleIdCapabilities", attributes: { capabilityType: "PUSH_NOTIFICATIONS" }, relationships: { bundleId: { data: { type: "bundleIds", id: bundle.id } } } },
  });
  console.log("Bildirim yetkisi açıldı");
}

// Paylaş menüsü uzantısının kendi App ID'si (app.styleland.social.share). Yoksa açılır; ek yetki istemez.
const shareId = `${BUNDLE_ID}.share`;
const share = (await api("GET", `/v1/bundleIds?filter[identifier]=${shareId}&limit=50`)).data.find((b) => b.attributes.identifier === shareId);
if (share) console.log("Paylaşım uzantısı kimliği zaten var");
else {
  await api("POST", "/v1/bundleIds", { data: { type: "bundleIds", attributes: { identifier: shareId, name: "Styleland Share", platform: "IOS" } } });
  console.log("Paylaşım uzantısı kimliği açıldı");
}
