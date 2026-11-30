#!/usr/bin/env bash
# Empaqueta build/kagami.app en un .dmg con acceso directo a /Applications.
# Se monta en un directorio temporal: iCloud (~/Documents) interfiere con
# hdiutil y codesign igual que con build-app.sh.
set -euo pipefail
cd "$(dirname "$0")/.."

APP="build/kagami.app"
[[ -d "$APP" ]] || ./scripts/build-app.sh
VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$APP/Contents/Info.plist")
OUT="build/kagami-${VERSION}.dmg"

STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
ditto "$APP" "$STAGE/root/kagami.app"
ln -s /Applications "$STAGE/root/Applications"
hdiutil create -volname "kagami ${VERSION}" -srcfolder "$STAGE/root" \
	-fs HFS+ -format UDZO -ov "$STAGE/kagami.dmg" >/dev/null
cp "$STAGE/kagami.dmg" "$OUT"
echo "Listo: $(pwd)/$OUT"
