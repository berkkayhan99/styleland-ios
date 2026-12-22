#!/usr/bin/env bash
# iOS simülatöründe Styleland'i açar, birkaç sayfanın ekran görüntüsünü alır ve uygulamanın çökmediğini doğrular.
# GitHub Actions (macOS) içinde .github/workflows/mobile-ios.yml çalıştırır.
# Kullanım: bash scripts/mobile/ios-sim-smoke.sh <App.app yolu> <çıktı klasörü>
#
# Sayfa değiştirmek için uygulama paketindeki capacitor.config.json'da server.url güncellenip uygulama yeniden
# açılır (simülatör derlemesi imzasız olduğundan paket içi dosya değiştirilebilir).
# Not: Yeni simülatörün ilk açılışı (veri taşıma) CI'da 5–7 dk sürebilir.
set -euo pipefail

APP_PATH="$1"
OUT="$2"
BUNDLE="app.styleland.social"
BASE="${STYLELAND_URL:-https://styleland.com.tr}"
mkdir -p "$OUT"
step() { echo "[$(date -u +%H:%M:%S)] $*"; }

# En yeni iOS sürümündeki en büyük iPhone (Pro Max → 6.9" ekran; App Store ekran görüntüsü boyutu)
PICK=$(xcrun simctl list devices available -j | python3 -c '
import json, re, sys
devs = json.load(sys.stdin)["devices"]
def ver(rt):
    m = re.search(r"iOS-(\d+)-(\d+)", rt)
    return (int(m.group(1)), int(m.group(2))) if m else (0, 0)
for rt in sorted((k for k in devs if "iOS" in k), key=ver, reverse=True):
    phones = [d for d in devs[rt] if d["name"].startswith("iPhone")]
    if not phones:
        continue
    pick = next((d for d in phones if "Pro Max" in d["name"]), None) or next((d for d in phones if "Plus" in d["name"]), None) or phones[0]
    print(pick["udid"], pick["name"], rt.rsplit(".", 1)[-1], sep="|")
    break
')
if [ -z "$PICK" ]; then
  echo "HATA: uygun iPhone simülatörü yok"
  xcrun simctl list devices available
  exit 1
fi
IFS="|" read -r UDID DEVICE_NAME RUNTIME <<< "$PICK"
step "Simülatör: $DEVICE_NAME · $RUNTIME ($UDID)"

xcrun simctl boot "$UDID" 2>/dev/null || true
xcrun simctl bootstatus "$UDID" -b > /dev/null
step "açıldı"
xcrun simctl status_bar "$UDID" override --time "9:41" --batteryState charged --batteryLevel 100 --cellularBars 4 --wifiBars 3 || true
# arama testi yerel sayfadan (http://localhost) açılır: yalnız bu test kopyasında izin verilir
/usr/libexec/PlistBuddy -c "Add :NSAppTransportSecurity dict" -c "Add :NSAppTransportSecurity:NSAllowsLocalNetworking bool true" "$APP_PATH/Info.plist" || true
xcrun simctl install "$UDID" "$APP_PATH"
step "uygulama kuruldu"
xcrun simctl privacy "$UDID" grant location "$BUNDLE" || true

CONTAINER=$(xcrun simctl get_app_container "$UDID" "$BUNDLE" app)
CONFIG="$CONTAINER/capacitor.config.json"
[ -f "$CONFIG" ] || { echo "HATA: $CONFIG yok (cap sync çalıştı mı?)"; exit 1; }

shoot() { # <dosya adı> <yol> <bekleme sn>
  local name="$1" path="$2" wait="${3:-20}"
  python3 - "$CONFIG" "$BASE$path" <<'PY'
import json, sys
path, url = sys.argv[1], sys.argv[2]
with open(path) as f:
    cfg = json.load(f)
cfg.setdefault("server", {})["url"] = url
with open(path, "w") as f:
    json.dump(cfg, f, indent=2)
PY
  xcrun simctl terminate "$UDID" "$BUNDLE" 2>/dev/null || true
  # Uygulama dili Türkçe (web arayüzü dili cihaz/uygulama dilinden seçer)
  xcrun simctl launch "$UDID" "$BUNDLE" -AppleLanguages "(tr-TR)" -AppleLocale tr_TR > /dev/null
  sleep "$wait"
  xcrun simctl io "$UDID" screenshot "$OUT/$name.png" > /dev/null
  # simülatördeki uygulama, Mac üzerinde paket yolundaki çalıştırılabilir dosyayla süreç olarak görünür
  if ! pgrep -f "$CONTAINER/App" > /dev/null; then
    echo "HATA: $path açıkken uygulama kapandı (çökme)"
    exit 1
  fi
  step "✓ $path → $OUT/$name.png"
}

# Sesli arama ekranı: gerçek arayüz kodu, sahte karşı taraf (test-sayfasi/arama.html). Canlı siteye arama yapılmaz.
if [ -f test-sayfasi/arama.html ]; then
  RAPOR="$OUT/arama-rapor.txt"; : > "$RAPOR"
  node test-sayfasi/sunucu.mjs test-sayfasi/arama.html "$RAPOR" 8099 > /dev/null &
  SUNUCU=$!
  SITE="$BASE"; BASE="http://localhost:8099"
  shoot arama-giden "/?faz=giden" 25
  shoot arama-gorusme "/?faz=aktif" 20
  shoot arama-gelen "/?faz=gelen" 20
  shoot arama-yanit "/?faz=yanit" 20
  xcrun simctl terminate "$UDID" "$BUNDLE" 2>/dev/null || true
  xcrun simctl openurl "$UDID" "http://localhost:8099/?faz=aktif&safari=1" || true
  sleep 30
  xcrun simctl io "$UDID" screenshot "$OUT/arama-safari.png" > /dev/null
  BASE="$SITE"
  kill "$SUNUCU" || true
  echo "=== arama raporu"; cat "$RAPOR"
fi

# Yerel arama motoru (CallEngine.swift): simülatördeki uygulama ↔ Chrome, gerçek WebRTC bağlantısı.
if [ -f test-sayfasi/cift.html ]; then
  npm i --no-save --ignore-scripts ws@8.18.3 playwright-core@1.56.1 > /dev/null 2>&1
  xcrun simctl privacy "$UDID" grant microphone "$BUNDLE" || true
  CIFT="$OUT/cift-rapor.txt"; : > "$CIFT"
  cift() { # <ara|gelen> <ek adres> <ek uygulama bağımsız değişkeni>
    local yon="$1" ek="$2"; shift 2
    node test-sayfasi/cift.mjs test-sayfasi/cift.html "$CIFT" 8098 "$yon" > /dev/null &
    local n=$!
    xcrun simctl terminate "$UDID" "$BUNDLE" 2>/dev/null || true
    # Chrome hazır olmadan uygulama aramasın
    for i in $(seq 1 60); do tail -n 1 "$CIFT" | grep -q "hazır" && break; sleep 1; done
    python3 - "$CONFIG" "http://localhost:8098/?me=a$ek" <<'PY'
import json, sys
cfg = json.load(open(sys.argv[1])); cfg.setdefault("server", {})["url"] = sys.argv[2]
json.dump(cfg, open(sys.argv[1], "w"), indent=2)
PY
    xcrun simctl terminate "$UDID" "$BUNDLE" 2>/dev/null || true
    xcrun simctl launch "$UDID" "$BUNDLE" -AppleLanguages "(tr-TR)" -AppleLocale tr_TR -callBase "http://localhost:8098" "$@" > /dev/null
    for i in $(seq 1 60); do grep -q "BAĞLANDI" "$CIFT" && break; kill -0 "$n" 2>/dev/null || break; sleep 1; done
    sleep 3
    xcrun simctl io "$UDID" screenshot "$OUT/cift-$yon.png" > /dev/null
    if wait "$n"; then step "✓ arama motoru: $yon"; else step "HATA arama motoru: $yon"; CIFT_HATA=1; fi
    : # rapor bir sonraki adım için işaretlenir
    sed -i '' 's/BAĞLANDI/bağlandı/' "$CIFT"
  }
  CIFT_HATA=0
  # makine o an çok yavaşsa ilk deneme çalma süresini kaçırabilir: her yön en çok iki kez denenir
  dene() { CIFT_HATA=0; cift "$@"; if [ "$CIFT_HATA" = 1 ]; then CIFT_HATA=0; cift "$@"; fi; [ "$CIFT_HATA" = 0 ] || CIFT_KALDI=1; }
  CIFT_KALDI=0
  dene gelen "&yanit=ac" -callNoKit YES
  dene ara "&yap=ara&kapat=40" -callNoKit YES
  # iPhone'un kendi arama ekranı (CallKit): simülatörde görüldüğü kadar, yalnız ekran görüntüsü
  node test-sayfasi/cift.mjs test-sayfasi/cift.html "$OUT/callkit-rapor.txt" 8098 gelen > /dev/null &
  N=$!; xcrun simctl terminate "$UDID" "$BUNDLE" 2>/dev/null || true; sleep 25
  xcrun simctl terminate "$UDID" "$BUNDLE" 2>/dev/null || true
  xcrun simctl launch "$UDID" "$BUNDLE" -AppleLanguages "(tr-TR)" -AppleLocale tr_TR -callBase "http://localhost:8098" > /dev/null
  sleep 20; xcrun simctl io "$UDID" screenshot "$OUT/callkit.png" > /dev/null
  kill "$N" 2>/dev/null || true
  echo "=== arama motoru raporu"; cat "$CIFT"; echo "=== callkit"; cat "$OUT/callkit-rapor.txt" || true
  xcrun simctl spawn "$UDID" log show --last 6m --style compact --predicate 'process == "App" AND (eventMessage CONTAINS[c] "callkit" OR eventMessage CONTAINS[c] "crash")' 2>/dev/null | tail -n 15 || true
  [ "$CIFT_KALDI" = 0 ] || exit 1
fi

shoot 1-akis "/" 35
# App Store ekran görüntüleri: girişsiz açılan, başka marka adı içermeyen sayfalar
shoot 2-kesfet "/kesfet" 35
shoot 3-gonderi "/p/p7" 35
shoot 4-profil "/u/selin.atelier" 35
shoot 5-akis "/akis" 35

# Çökme/hata kaydı (bilgi amaçlı)
xcrun simctl spawn "$UDID" log show --last 10m --style compact \
  --predicate 'process == "App" AND (messageType == error OR messageType == fault)' 2>/dev/null | tail -n 25 > "$OUT/uygulama-log.txt" || true
step "Simülatör testi tamam: $DEVICE_NAME · $RUNTIME"
