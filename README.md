# Styleland iOS

Styleland'in App Store uygulaması için iOS kabuğu (Capacitor 8). Uygulama, https://styleland.com.tr adresini
WebView içinde açar; internet yoksa `mobile-shell/index.html` çevrimdışı sayfası görünür.

Sitenin asıl kodu bu depoda değildir. Bu depo yalnızca iOS derlemesini GitHub Actions'ın ücretsiz macOS
sunucularında yapabilmek için herkese açıktır. İçinde gizli bilgi yoktur: imzalama anahtarları GitHub
secrets'tadır ve yalnızca derleme sırasında kullanılır.

## Yayın

- GitHub → Actions → **iOS** → Run workflow → `yukle: true`, `surum: 1.0.0`
- ya da etiket: `git tag ios-v1.0.0 && git push origin ios-v1.0.0`

Gerekli secrets (bir kez, `scripts/ios-imza-kur.ps1 -Repo berkkayhan99/styleland-ios` ile):
`APP_STORE_CONNECT_ISSUER_ID`, `APP_STORE_CONNECT_KEY_IDENTIFIER`, `APP_STORE_CONNECT_PRIVATE_KEY`, `CERTIFICATE_PRIVATE_KEY`.
## Uygulama içi reklam (Google AdMob)

Kabukta `@capacitor-community/admob` eklentisi var; reklamın nerede, ne sıklıkla ve kime gösterileceğine site karar verir
(gizli styleland deposu `src/lib/ads/config.ts`: yalnızca Keşfet'te seyrek native kart, ilk 24 saat reklam yok, varsayılan
kişiselleştirilmemiş, takip izni yalnızca kullanıcı Ayarlar'dan kişiselleştirmeyi açınca). Gerçek reklam için:

- **Uygulama kimliği** (`ca-app-pub-…~…`): `ios/App/App/Info.plist` → `GADApplicationIdentifier`. Şimdilik Google'ın test kimliği.
- **Native reklam birimi** (`ca-app-pub-…/…`): sitede `ADMOB_IDS.native.ios`.

Uygulamada test reklamı: `https://styleland.com.tr/kesfet?reklam=test` (`?reklam=kapat` kapatır).
