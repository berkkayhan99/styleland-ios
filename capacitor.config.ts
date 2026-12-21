import type { CapacitorConfig } from "@capacitor/cli";

/**
 * Styleland native shells (iOS + Android) from the same Next.js codebase.
 *
 * The app needs server features (AI vision / alternatives API routes), so the native
 * WebView loads the deployed web app (Cloudflare Workers free plan). `mobile-shell/` is the bundled
 * offline fallback page shown if the network is unavailable at launch.
 *
 *   CAP_SERVER_URL=https://styleland.com.tr npx cap sync
 *   Local dev on the Android emulator: CAP_SERVER_URL=http://10.0.2.2:3000 npx cap run android
 *   Local dev on the iOS simulator (macOS): CAP_SERVER_URL=http://localhost:3000 npx cap run ios
 */
const serverUrl = process.env.CAP_SERVER_URL ?? "https://styleland.com.tr";
const insecure = serverUrl.startsWith("http://");

const config: CapacitorConfig = {
  appId: "com.styleland.app",
  appName: "Styleland",
  webDir: "mobile-shell",
  server: {
    url: serverUrl,
    cleartext: insecure,
    errorPath: "index.html",
    // Keep third-party pages outside the native bridge. API and image requests still work.
    // Apple ile giriş (web akışı) uygulama içinde kalır: oturum çerezi WebView'de açılır. Google WebView'i engellediği
    // için sistem tarayıcısında yapılır ve app.styleland.social:// adresiyle geri döner (oauth-buttons.tsx).
    allowNavigation: ["appleid.apple.com"],
  },
  // WebView arkası: marka kremi (#F9F5F0) — sayfa yüklenirken siyah flaş olmasın
  ios: {
    // site, Google girişinin uygulamaya dönüş yolunu bilen sürümü (1.0.1+) bu imzadan tanır
    // 1.0.4 işareti = mikrofon izni olan yapı (web: call-client.ts → iosAppWithoutMic); mağaza sürüm adından bağımsızdır
    appendUserAgent: "StylelandIOS/1.0.4",
    contentInset: "never",
    backgroundColor: "#F9F5F0",
    preferredContentMode: "mobile",
  },
  android: {
    appendUserAgent: "StylelandAndroid/1.0.2",
    backgroundColor: "#F9F5F0",
    allowMixedContent: insecure,
  },
  plugins: {
    StatusBar: { overlaysWebView: true, style: "DEFAULT" },
  },
};

export default config;
