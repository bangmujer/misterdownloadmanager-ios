#!/bin/bash
# install-mdm-mac.sh — Pasang Mister Download Manager di macOS, sekali jalan.
# Yang dilakukan script ini, otomatis:
#   1. Unduh DMG terbaru (rolling release 'latest' GitHub)
#   2. Mount DMG, salin app ke /Applications (timpa versi lama)
#   3. Hapus atribut karantina: xattr -cr (pengganti klik-kanan > Open)
#   4. Perbaiki bit executable (jaga-jaga kalau DMG lama v1.1.15/16)
#   5. Unmount DMG, hapus file unduhan, buka app
# Cara pakai di Mac: bash install-mdm-mac.sh
set -e
DMG_URL="https://github.com/bangmujer/misterdownloadmanager-ios/releases/download/latest/MisterDownloadManager.dmg"
TMP_DMG="/tmp/MisterDownloadManager.dmg"
MOUNT="/tmp/mdm-mount"
APP="Mister Download Manager.app"
BIN="/Applications/$APP/Contents/MacOS/Mister Download Manager"

cleanup() {
  hdiutil detach "$MOUNT" 2>/dev/null || true
  rm -f "$TMP_DMG"
}
trap cleanup EXIT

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
echo "Selesai - Mister Download Manager sudah terpasang dan terbuka."
