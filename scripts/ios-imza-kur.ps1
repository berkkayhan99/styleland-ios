<#
.SYNOPSIS
  Styleland iOS bulut derlemesi için GitHub secrets kurulumu. Bir kez, hesap sahibi çalıştırır.

.DESCRIPTION
  1. App Store Connect API anahtarını (.p8), Key ID ve Issuer ID'yi GitHub secrets'a yazar.
  2. Dağıtım sertifikası için 2048-bit RSA özel anahtar üretir (yoksa) ve onu da secrets'a yazar.
     Anahtar dosyası: %USERPROFILE%\.styleland-ios\sertifika-anahtari.pem
  Değerler ekrana basılmaz. Ayrıntılar: docs/store/MAGAZA-YAYIN.md §2

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File scripts\ios-imza-kur.ps1
  (İndirilenler'deki en yeni AuthKey_*.p8 dosyasını bulur, Issuer ID'yi sorar.)

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File scripts\ios-imza-kur.ps1 -P8 "C:\yol\AuthKey_ABC123XYZ9.p8" -IssuerId "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"
#>
param(
  [string] $P8,
  [string] $IssuerId,
  [string] $KeyId,
  [string] $Repo = "berkkayhan99/styleland-ios"
)
$ErrorActionPreference = "Stop"

# .p8 verilmediyse İndirilenler'deki en yeni AuthKey_*.p8 dosyası kullanılır
if (-not $P8) {
  $found = Get-ChildItem -Path (Join-Path $env:USERPROFILE "Downloads") -Filter "AuthKey_*.p8" -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending | Select-Object -First 1
  if (-not $found) { throw "İndirilenler klasöründe AuthKey_*.p8 yok. App Store Connect'ten indirip tekrar çalıştır ya da -P8 ile yolunu ver." }
  $P8 = $found.FullName
  Write-Host "API anahtarı dosyası: $P8"
}
# Issuer ID verilmediyse sorulur (App Store Connect → Integrations → App Store Connect API sayfasının üstünde)
if (-not $IssuerId) { $IssuerId = Read-Host "Issuer ID'yi yapıştır" }

function Find-Tool([string] $Name, [string[]] $Fallbacks) {
  $cmd = Get-Command $Name -ErrorAction SilentlyContinue
  if ($cmd) { return $cmd.Source }
  foreach ($f in $Fallbacks) { if (Test-Path -LiteralPath $f) { return $f } }
  throw "$Name bulunamadı."
}

if (-not (Test-Path -LiteralPath $P8)) { throw ".p8 dosyası bulunamadı: $P8" }
if (-not $KeyId) {
  $leaf = Split-Path -Leaf $P8
  if ($leaf -match '^AuthKey_([A-Z0-9]+)\.p8$') { $KeyId = $Matches[1] }
  else { throw "Key ID dosya adından okunamadı ($leaf). -KeyId ile ver." }
}
$IssuerId = $IssuerId.Trim()
if ($IssuerId -notmatch '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$') {
  throw "Issuer ID biçimi beklenen gibi değil (xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx)."
}
$p8Text = Get-Content -LiteralPath $P8 -Raw
if ($p8Text -notmatch 'BEGIN PRIVATE KEY') { throw ".p8 dosyası beklenen biçimde değil." }

$gh = Find-Tool "gh" @("$env:LOCALAPPDATA\Programs\gh\bin\gh.exe", "$env:ProgramFiles\GitHub CLI\gh.exe")
$node = Find-Tool "node" @("$env:LOCALAPPDATA\Programs\node\node-v24.22.3-win-x64\node.exe", "$env:ProgramFiles\nodejs\node.exe")

# Sertifika özel anahtarı bir kez üretilir. Aynı anahtar kaldıkça iş akışı Apple'daki aynı sertifikayı yeniden kullanır.
$dir = Join-Path $env:USERPROFILE ".styleland-ios"
$keyFile = Join-Path $dir "sertifika-anahtari.pem"
if (-not (Test-Path -LiteralPath $keyFile)) {
  New-Item -ItemType Directory -Force -Path $dir | Out-Null
  $js = "const c=require('crypto');const k=c.generateKeyPairSync('rsa',{modulusLength:2048,publicKeyEncoding:{type:'spki',format:'pem'},privateKeyEncoding:{type:'pkcs1',format:'pem'}});require('fs').writeFileSync(process.argv[1],k.privateKey)"
  & $node -e $js $keyFile
  if ($LASTEXITCODE -ne 0) { throw "Sertifika anahtarı üretilemedi." }
  Write-Host "Yeni sertifika anahtarı üretildi: $keyFile"
} else {
  Write-Host "Mevcut sertifika anahtarı kullanılıyor: $keyFile"
}

function Set-RepoSecretValue([string] $Name, [string] $Value) {
  & $gh secret set $Name --repo $Repo --body $Value
  if ($LASTEXITCODE -ne 0) { throw "$Name yazılamadı. 'gh auth status' ile GitHub girişini kontrol et." }
  Write-Host "  OK $Name"
}
function Set-RepoSecretFile([string] $Name, [string] $Text) {
  $Text | & $gh secret set $Name --repo $Repo
  if ($LASTEXITCODE -ne 0) { throw "$Name yazılamadı. 'gh auth status' ile GitHub girişini kontrol et." }
  Write-Host "  OK $Name"
}

Write-Host "GitHub secrets yazılıyor ($Repo)..."
Set-RepoSecretValue "APP_STORE_CONNECT_ISSUER_ID" $IssuerId
Set-RepoSecretValue "APP_STORE_CONNECT_KEY_IDENTIFIER" $KeyId
Set-RepoSecretFile "APP_STORE_CONNECT_PRIVATE_KEY" $p8Text
Set-RepoSecretFile "CERTIFICATE_PRIVATE_KEY" (Get-Content -LiteralPath $keyFile -Raw)
Write-Host ""
Write-Host "Tamam. Bu iki dosyayı parola yöneticine yedekle:"
Write-Host "  $P8"
Write-Host "  $keyFile"
Write-Host "Sonraki adım: GitHub > Actions > iOS > Run workflow (yükle: evet) ya da Claude'a 'iOS yüklemesini başlat' de."
