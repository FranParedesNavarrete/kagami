#!/usr/bin/env bash
# SenderSession REAL (sin captura: frames sinteticos) -> server REAL -> web TV
# REAL en Chromium. Valida el SDP, el trickle ICE y la decodificacion en el
# navegador. Uso: scripts/smoke-e2e-web.sh [h264|vp8] [--real-capture]
# Con --drop-at N corta la señalizacion a los N s y exige volver a "sharing".
# Con --real-capture usa ScreenCaptureKit de verdad (hace falta el permiso).
set -euo pipefail

cd "$(dirname "$0")/.."
REPO=$(cd ../.. && pwd)
PORT="${KAGAMI_SMOKE_PORT:-17432}"
SECONDS_RUN="${KAGAMI_SMOKE_SECONDS:-14}"
NODE="${NODE:-node}"
CODEC="${1:-vp8}"
shift || true
EXTRA="$*"
TMP=$(mktemp -d)
SERVER_PID=""
cleanup() {
	[ -n "${TV_PID:-}" ] && kill "$TV_PID" 2>/dev/null || true
	[ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null || true
	rm -rf "$TMP"
}
trap cleanup EXIT

swift build -c release --product kagami-selftest >/dev/null
KAGAMI_PORT="$PORT" "$NODE" "$REPO/apps/server/dist/index.js" >"$TMP/server.log" 2>&1 &
SERVER_PID=$!
sleep 2

TV_ALLOW_STATIC=$([[ "$EXTRA" == *--extra-screen* ]] && echo 1 || echo 0) "$NODE" scripts/smoke-tv-browser.mjs "http://127.0.0.1:$PORT" "${KAGAMI_TV_SECONDS:-$((SECONDS_RUN + 16))}" >"$TMP/tv.log" 2>&1 &
TV_PID=$!
for _ in $(seq 1 100); do
	grep -q "^CODE=" "$TMP/tv.log" 2>/dev/null && break
	sleep 0.2
done
CODE=$(sed -n 's/^CODE=//p' "$TMP/tv.log" | head -1)
echo "room code: $CODE (codec preference: $CODEC)"

"$(swift build -c release --show-bin-path)/kagami-selftest" --room "http://127.0.0.1:$PORT" "$CODE" "$CODEC" "$SECONDS_RUN" $EXTRA
wait "$TV_PID" && TV_STATUS=0 || TV_STATUS=$?
TV_PID=""
cat "$TMP/tv.log"
[ "$TV_STATUS" -eq 0 ] && echo "E2E OK" || { echo "E2E FAIL"; exit 1; }
