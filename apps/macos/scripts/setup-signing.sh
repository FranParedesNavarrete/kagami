#!/usr/bin/env bash
# Crea (una sola vez) un certificado de firma local y estable para kagami.
#
# Por que: con firma ad-hoc (`codesign -s -`) el requisito designado es el
# cdhash del binario, que cambia en cada compilacion. macOS (TCC) ata el
# permiso de Grabacion de pantalla a ese requisito, asi que cada build nueva
# pierde el permiso aunque "kagami" siga marcado en Ajustes. Firmando con un
# certificado propio el requisito pasa a ser "este bundle id + este
# certificado", y el permiso sobrevive a las recompilaciones.
#
# El certificado vive en un llavero dedicado con contraseña aleatoria, para
# que codesign lo use sin dialogos y sin tocar el llavero de sesion.
set -euo pipefail
# /usr/bin/openssl (LibreSSL) a proposito: el PKCS#12 de OpenSSL 3 usa un MAC
# que `security import` no acepta.

DIR="$HOME/Library/Application Support/kagami-signing"
KEYCHAIN="$DIR/signing.keychain-db"
PASSFILE="$DIR/keychain-password"
NAME="kagami Local Signing"

if [[ -f "$KEYCHAIN" ]]; then
	echo "Ya existe: $KEYCHAIN"
	exit 0
fi

mkdir -p "$DIR"
chmod 700 "$DIR"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

/usr/bin/openssl rand -hex 24 >"$PASSFILE"
chmod 600 "$PASSFILE"
PASS=$(cat "$PASSFILE")

cat >"$TMP/cert.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
CNF

/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
	-keyout "$TMP/key.pem" -out "$TMP/cert.pem" -config "$TMP/cert.cnf" 2>/dev/null
/usr/bin/openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
	-name "$NAME" -out "$TMP/cert.p12" -passout pass:kagami 2>/dev/null

security create-keychain -p "$PASS" "$KEYCHAIN"
security set-keychain-settings "$KEYCHAIN"
security unlock-keychain -p "$PASS" "$KEYCHAIN"
security import "$TMP/cert.p12" -k "$KEYCHAIN" -P kagami -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple: -s -k "$PASS" "$KEYCHAIN" >/dev/null

echo "Certificado \"$NAME\" creado en $KEYCHAIN"
