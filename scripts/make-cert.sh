#!/bin/zsh
# Creates the local code-signing identity "Closy Dev" in a keychain of its own, with no password
# prompt. Signed with it, every build has the same identity for macOS ("identifier dev.closy.app
# and certificate leaf = H…" instead of an ad-hoc hash that changes with every build), so the
# Microphone, System Audio and Screen Recording permissions survive rebuilds and updates.
#
# Why no trust step: codesign signs with an untrusted self-signed identity as long as its keychain
# is on the search list (checked 05.11.2026, macOS 15.5), and the designated requirement pins the
# certificate itself, not a chain. Trusting it would need the login password, which is not needed.
# The keychain's password below only guards this local, self-signed signing key.
set -euo pipefail
NAME="Closy Dev"
KC=~/Library/Keychains/closy-signing.keychain-db
PW=closy-local-signing

if [[ -f $KC ]] && security find-identity -p codesigning "$KC" 2>/dev/null | grep -q "\"$NAME\""; then
  echo "Identity \"$NAME\" already exists ($KC)"
  exit 0
fi

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/cfg" <<CFG
[req]
distinguished_name=dn
x509_extensions=ext
prompt=no
[dn]
CN=$NAME
[ext]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
CFG
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$TMP/cfg" -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
/usr/bin/openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -name "$NAME" -passout pass:closy -out "$TMP/id.p12" 2>/dev/null

[[ -f $KC ]] || security create-keychain -p "$PW" "$KC"
security set-keychain-settings "$KC"            # no auto-lock
security unlock-keychain -p "$PW" "$KC"
security import "$TMP/id.p12" -k "$KC" -P closy -T /usr/bin/codesign >/dev/null
# Lets codesign use the key without a "codesign wants to use your keychain" dialog.
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$PW" "$KC" >/dev/null
# codesign only finds identities in keychains on the search list.
current=("${(@f)$(security list-keychains -d user | sed -E 's/^[[:space:]]*"(.*)"$/\1/')}")
if [[ ${current[(Ie)$KC]} -eq 0 ]]; then
  security list-keychains -d user -s "${current[@]}" "$KC"
fi
echo "Created \"$NAME\" in $KC. Builds are signed with it from now on; grant the permissions once more, they stick after that."
