#!/usr/bin/env bash
# Interoperabilidad de señalizacion contra el server REAL (build de
# apps/server/dist) en un puerto temporal. Una "pantalla" Node crea la sala;
# kagami-smoke (KagamiCore) se une, envia oferta/ice y comprueba lo relayado.
set -euo pipefail

cd "$(dirname "$0")/.."
REPO=$(cd ../.. && pwd)
PORT="${KAGAMI_SMOKE_PORT:-17431}"
NODE="${NODE:-node}"
TMP=$(mktemp -d)
SERVER_PID=""
SCREEN_PID=""
cleanup() {
	[ -n "${KEEP_LOG:-}" ] && cp "$TMP/server.log" "$KEEP_LOG" 2>/dev/null || true
	[ -n "$SCREEN_PID" ] && kill "$SCREEN_PID" 2>/dev/null || true
	[ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null || true
	rm -rf "$TMP"
}
trap cleanup EXIT

swift build --product kagami-smoke >/dev/null

KAGAMI_PORT="$PORT" "$NODE" "$REPO/apps/server/dist/index.js" >"$TMP/server.log" 2>&1 &
SERVER_PID=$!
for _ in $(seq 1 50); do
	grep -q "listening" "$TMP/server.log" 2>/dev/null && break
	sleep 0.2
done

"$NODE" scripts/smoke-screen.mjs "ws://127.0.0.1:$PORT/ws" >"$TMP/screen.log" 2>&1 &
SCREEN_PID=$!
for _ in $(seq 1 50); do
	grep -q "^CODE=" "$TMP/screen.log" 2>/dev/null && break
	sleep 0.1
done
CODE=$(sed -n 's/^CODE=//p' "$TMP/screen.log" | head -1)
echo "room code: $CODE"

SMOKE="$(swift build --show-bin-path)/kagami-smoke"
echo "--- bogus code"
"$SMOKE" "ws://127.0.0.1:$PORT/ws" 2222 --expect-error
echo "--- happy path + abnormal socket drop and resume of the same room"
"$SMOKE" "ws://127.0.0.1:$PORT/ws" "$CODE" --resume
wait "$SCREEN_PID"
echo "--- screen side"
cat "$TMP/screen.log"
grep -q "peer-disconnected" "$TMP/screen.log" || { echo "screen never saw peer-disconnected"; exit 1; }
grep -q "peer-resumed" "$TMP/screen.log" || { echo "screen never saw peer-resumed"; exit 1; }
grep -q "SCREEN_OK" "$TMP/screen.log" || { echo "screen failed"; exit 1; }
echo "SMOKE OK"
