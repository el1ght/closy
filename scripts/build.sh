#!/bin/zsh
# Builds build/Closy.app: the Swift app, the Claude Agent SDK sidecar, and the runtimes they need,
# so nothing has to be installed with Homebrew: Node.js runs the sidecar, uv sets up Python for the
# Phonon speech engine on first launch.
# Usage: scripts/build.sh [--run]      (./install.sh does the whole setup, builds and installs)
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
APP=${CLOSY_APP:-$ROOT/build/Closy.app} # CLOSY_APP: build somewhere else (e.g. while Closy runs from build/)

# Pinned official builds, checked against these SHA-256 sums (from nodejs.org SHASUMS256.txt and
# the uv GitHub release .sha256 file).
NODE_VERSION=24.22.2 # LTS
NODE_SHA256=aa9549349e47dffaa42dcf95d6e06ade8c4bdafc980979883b88767670df385a
UV_VERSION=0.13.5
UV_SHA256=743f85035a1996ecb350659e01cd9faea9709829be09b1b4b03c73eaf3c9cd73
VENDOR=$ROOT/build/vendor
NODE_DIR=$VENDOR/node-v$NODE_VERSION-darwin-arm64
UV_DIR=$VENDOR/uv-$UV_VERSION

fetch() { # url sha256 file
  local url=$1 sum=$2 out=$3
  if [[ -f $out ]] && echo "$sum  $out" | shasum -a 256 -c --status; then return 0; fi
  mkdir -p "${out:h}"
  # Retries and resumes: a dropped connection mid-download should not fail the whole build.
  curl -fL --retry 5 --retry-all-errors --retry-delay 2 -C - --progress-bar "$url" -o "$out.part"
  if ! echo "$sum  $out.part" | shasum -a 256 -c --status; then
    rm -f "$out.part"
    echo "✗ checksum mismatch: $url" >&2
    exit 1
  fi
  mv "$out.part" "$out"
}

echo "→ runtimes: Node.js $NODE_VERSION, uv $UV_VERSION"
if [[ ! -x $NODE_DIR/bin/node ]]; then
  fetch "https://nodejs.org/dist/v$NODE_VERSION/node-v$NODE_VERSION-darwin-arm64.tar.gz" $NODE_SHA256 "$VENDOR/node-v$NODE_VERSION.tar.gz"
  tar -xzf "$VENDOR/node-v$NODE_VERSION.tar.gz" -C "$VENDOR"
fi
if [[ ! -x $UV_DIR/uv ]]; then
  fetch "https://github.com/astral-sh/uv/releases/download/$UV_VERSION/uv-aarch64-apple-darwin.tar.gz" $UV_SHA256 "$VENDOR/uv-$UV_VERSION.tar.gz"
  mkdir -p "$UV_DIR"
  tar -xzf "$VENDOR/uv-$UV_VERSION.tar.gz" -C "$UV_DIR" --strip-components 1
fi

echo "→ sidecar deps"
# Only when package-lock.json changed. The SDK's own Claude Code binaries (optional dependencies,
# ~260 MB) are skipped: the sidecar runs the user's installed `claude`.
if [[ ! -f sidecar/node_modules/.package-lock.json || sidecar/package-lock.json -nt sidecar/node_modules/.package-lock.json ]]; then
  (cd sidecar && PATH="$NODE_DIR/bin:$PATH" npm ci --omit=optional --no-audit --no-fund)
fi

echo "→ swift build (release)"
swift build -c release --product Closy
BIN=$(swift build -c release --show-bin-path)

echo "→ bundle"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Resources/agent" "$APP/Contents/Resources/stt"
cp "$BIN/Closy" "$APP/Contents/MacOS/Closy"
cp "$NODE_DIR/bin/node" "$APP/Contents/Helpers/node"
cp "$UV_DIR/uv" "$APP/Contents/Helpers/uv"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"   # scripts/make-icon.swift draws it
cp -R Resources/*.lproj "$APP/Contents/Resources/"   # permission prompts in uk / ru / en
# Where the app looks for an optional .env (the path only, never a key).
plutil -insert ClosyRepo -string "$ROOT" "$APP/Contents/Info.plist"
# `claude` as this shell finds it: a GUI app does not get nvm and other PATH setups.
if CLAUDE_BIN=$(command -v claude 2>/dev/null) && [[ $CLAUDE_BIN == /* ]]; then
  plutil -insert ClosyClaude -string "$CLAUDE_BIN" "$APP/Contents/Info.plist"
fi
# SwiftPM resource bundles of dependencies, if any
for b in "$BIN"/*.bundle(N); do cp -R "$b" "$APP/Contents/Resources/"; done
cp sidecar/agent.mjs sidecar/package.json "$APP/Contents/Resources/agent/"
cp stt/phonon_sidecar.py stt/constraints.txt "$APP/Contents/Resources/stt/"
rsync -a --exclude '@anthropic-ai/claude-agent-sdk-*' --exclude '.bin' sidecar/node_modules "$APP/Contents/Resources/agent/"

echo "→ codesign"
# A stable identity keeps macOS privacy permissions across rebuilds; ad-hoc signatures change
# with every build, so permissions would have to be granted again. See scripts/make-cert.sh.
SIGN_KC=~/Library/Keychains/closy-signing.keychain-db
SIGN_ID=""
if [[ -f $SIGN_KC ]]; then
  security unlock-keychain -p closy-local-signing "$SIGN_KC" 2>/dev/null || true
  SIGN_ID=$(security find-identity -p codesigning "$SIGN_KC" 2>/dev/null | awk '/"Closy Dev"/ {print $2; exit}')
fi
if [[ -n $SIGN_ID ]]; then
  codesign --force --deep --sign "$SIGN_ID" --keychain "$SIGN_KC" "$APP"
  echo "  signed with \"Closy Dev\" (permissions survive rebuilds)"
elif security find-identity -p codesigning 2>/dev/null | grep -q "\"${CLOSY_SIGN_IDENTITY:-Closy Dev}\""; then
  codesign --force --deep --sign "${CLOSY_SIGN_IDENTITY:-Closy Dev}" "$APP"   # an older login-keychain identity
else
  codesign --force --deep --sign - "$APP"
  echo "  (ad-hoc signature: macOS asks for permissions again after every rebuild; scripts/make-cert.sh fixes that)"
fi
du -sh "$APP" | awk '{print "→ built: " $2 " (" $1 ")"}'

if [[ "${1:-}" == "--run" ]]; then
  scripts/quit-closy.sh
  open "$APP" || { sleep 1; open "$APP"; }
fi
