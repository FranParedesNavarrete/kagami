#!/usr/bin/env bash
# Compila en release y ensambla build/kagami.app con firma ad-hoc.
# La firma ad-hoc con identificador fijo hace que el permiso de Grabacion de
# pantalla (TCC) se asocie a un bundle estable entre compilaciones.
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT=$(pwd)
# Destino final; KAGAMI_OUT_DIR lo cambia (p. ej. ~/Applications).
OUT_DIR="${KAGAMI_OUT_DIR:-$ROOT/build}"
# Se ensambla y firma en un directorio temporal: si el repo esta en una
# carpeta sincronizada (iCloud/File Provider), el sistema pega xattr a los
# directorios del bundle y codesign los rechaza como "detritus".
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
APP="$STAGE/kagami.app"

swift build -c release --product KagamiMac
BIN_DIR=$(swift build -c release --show-bin-path)

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/KagamiMac" "$APP/Contents/MacOS/KagamiMac"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
for lproj in Resources/*.lproj; do
	cp -R "$lproj" "$APP/Contents/Resources/"
done

# WebRTC.framework viene del xcframework binario y se enlaza dinamicamente:
# hay que embeberlo y apuntar el rpath del ejecutable a Contents/Frameworks.
# El patron es sobre el directorio de slice del xcframework (macos-*), no
# sobre la ruta completa: este repo vive en una carpeta llamada "macos".
WEBRTC_FW=$(ls -d "$ROOT"/.build/artifacts/*/WebRTC/WebRTC.xcframework/macos-*/WebRTC.framework 2>/dev/null | head -1)
if [ -z "$WEBRTC_FW" ]; then echo "WebRTC.framework no encontrado en .build/artifacts" >&2; exit 1; fi
mkdir -p "$APP/Contents/Frameworks"
cp -R "$WEBRTC_FW" "$APP/Contents/Frameworks/"
if ! otool -l "$APP/Contents/MacOS/KagamiMac" | grep -q "@executable_path/../Frameworks"; then
	install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP/Contents/MacOS/KagamiMac"
fi

# Firma de dentro hacia fuera: framework y luego el bundle. Se limpian los
# xattr heredados del xcframework, que codesign rechaza.
xattr -cr "$APP"
codesign --force -s - "$APP/Contents/Frameworks/WebRTC.framework"
codesign --force -s - --identifier es.kagami.mac "$APP"
codesign --verify --verbose=1 "$APP"

mkdir -p "$OUT_DIR"
rm -rf "$OUT_DIR/kagami.app"
ditto --noextattr --noqtn "$APP" "$OUT_DIR/kagami.app"
codesign --verify --verbose=1 "$OUT_DIR/kagami.app"

echo "Listo: $OUT_DIR/kagami.app"
