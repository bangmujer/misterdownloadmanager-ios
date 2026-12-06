#!/bin/bash
# install-mjr-browser-native.sh — Pasang MJR Browser Native (Chromium/CEF) di macOS, sekali jalan.
# Yang dilakukan script ini, otomatis:
#   1. Pilih DMG sesuai arsitektur: Apple Silicon (arm64) atau Intel (x86_64)
#   2. Unduh DMG terbaru (rolling release 'latest' GitHub)
#   3. Mount DMG, salin app ke /Applications (timpa versi lama)
#   4. Hapus atribut karantina: xattr -cr (pengganti klik-kanan > Open)
#   5. Perbaiki bit executable, unmount DMG, hapus file unduhan, buka app
# Cara pakai di Mac (arsitektur terdeteksi otomatis):
#   bash install-mjr-browser-native.sh
# Paksa arsitektur lain:
#   bash install-mjr-browser-native.sh --arm    # Apple Silicon
#   bash install-mjr-browser-native.sh --intel  # Intel
set -e

ARCH=""
while [ $# -gt 0 ]; do
  case "$1" in
    --arm) ARCH="arm64";;
    --intel) ARCH="intel";;
    -h|--help)
      echo "Pakai: bash install-mjr-browser-native.sh [--arm|--intel]"
      echo "  tanpa flag: arsitektur terdeteksi otomatis (uname -m)."
      echo "  --arm:   pasang DMG Apple Silicon (MJRBrowser-Native-arm64.dmg)"
      echo "  --intel: pasang DMG Intel (MJRBrowser-Native-intel.dmg)"
      exit 0;;
    *) echo "error: opsi tidak dikenal: $1 (pakai --arm, --intel, atau --help)" >&2; exit 1;;
  esac
  shift
done

if [ -z "$ARCH" ]; then
  case "$(uname -m)" in
    arm64) ARCH="arm64";;
    x86_64) ARCH="intel";;
    *) echo "error: arsitektur tidak dikenal: $(uname -m) — pakai --arm atau --intel" >&2; exit 1;;
  esac
fi

if command -v sw_vers >/dev/null 2>&1; then
  OS_MAJOR="$(sw_vers -productVersion | cut -d. -f1)"
  if [ "$OS_MAJOR" -lt 14 ] 2>/dev/null; then
    echo "peringatan: MJR Browser Native butuh macOS 14 atau lebih baru (terdeteksi $OS_MAJOR) — install tetap dilanjutkan."
  fi
fi

DMG_NAME="MJRBrowser-Native-${ARCH}.dmg"
DMG_URL="https://github.com/bangmujer/mjr-browser-ios-macos/releases/download/latest/${DMG_NAME}"
TMP_DMG="/tmp/${DMG_NAME}"
MOUNT="/tmp/mjr-native-mount"
APP="MJR Browser Native.app"
BIN="/Applications/$APP/Contents/MacOS/MJR Browser Native"

cleanup() {
  hdiutil detach "$MOUNT" 2>/dev/null || true
  rm -f "$TMP_DMG"
}
trap cleanup EXIT

echo "Arsitektur: $ARCH ($DMG_NAME)"
echo "1/5 Unduh DMG terbaru..."
curl -fL -o "$TMP_DMG" "$DMG_URL"
echo "    ukuran: $(du -h "$TMP_DMG" | cut -f1)"

echo "2/5 Mount DMG..."
hdiutil detach "$MOUNT" 2>/dev/null || true
mkdir -p "$MOUNT"
hdiutil attach "$TMP_DMG" -nobrowse -mountpoint "$MOUNT" >/dev/null

echo "3/5 Salin ke /Applications..."
pkill -f "$APP" 2>/dev/null || true
rm -rf "/Applications/$APP"
cp -R "$MOUNT/$APP" /Applications/

echo "4/5 Reset karantina + perbaiki executable..."
xattr -cr "/Applications/$APP"
chmod +x "$BIN" 2>/dev/null || true

echo "5/5 Bersih-bersih + buka app..."
open "/Applications/$APP"
echo "Selesai - MJR Browser Native sudah terpasang dan terbuka."
