#!/bin/zsh
# Closy: one command to set up, update and start.
#   ./install.sh          first time, and again after every `git pull`
# What it does, skipping whatever is already done:
#   1. checks the Mac (Apple Silicon, macOS 15+) and Swift (Xcode or the Command Line Tools);
#   2. Claude Code: installs it with Anthropic's official installer if missing, then signs in
#      (browser, your Pro / Max / Team / Console account);
#   3. a local code-signing identity (no prompt), so macOS keeps Closy's permissions across updates;
#   4. builds Closy (Node.js and uv are downloaded and bundled, nothing else to install);
#   5. puts it into ~/Applications and starts it.
set -euo pipefail
cd "$(dirname "$0")"
ROOT=$PWD
autoload -Uz is-at-least

step() { print -P "\n%F{cyan}%B→%b%f $*"; }
ok()   { print -P "%F{green}✓%f $*"; }
warn() { print -P "%F{yellow}!%f $*"; }
die()  { print -P "%F{red}✗%f $*" >&2; exit 1; }
ask()  { # ask "Question?" → 0 for yes (Enter = yes); no terminal = yes
  [[ -t 0 ]] || return 0
  local a; read "a?$1 [Y/n] "; [[ -z $a || $a == [YyДд]* ]]
}

step "Mac"
[[ $(uname -m) == arm64 ]] || die "Closy needs a Mac with Apple Silicon."
MACOS=$(sw_vers -productVersion)
is-at-least 15.0 "$MACOS" || die "Closy needs macOS 15 or later (this Mac has $MACOS)."
ok "macOS $MACOS, Apple Silicon"

step "Swift"
if ! xcrun --find swift >/dev/null 2>&1; then
  warn "Swift is not installed. macOS now offers the Command Line Tools (a few minutes)."
  xcode-select --install 2>/dev/null || true
  die "When that install finishes, run ./install.sh again."
fi
SWIFT=$(swift --version 2>&1 | sed -nE 's/.*Swift version ([0-9]+(\.[0-9]+)+).*/\1/p' | head -1)
is-at-least 6.0 "${SWIFT:-0}" || die "Swift ${SWIFT:-?} is too old, 6.0+ is needed: update Xcode or the Command Line Tools (System Settings → Software Update)."
ok "Swift $SWIFT"

step "Claude Code"
CLAUDE=$(command -v claude 2>/dev/null || true)
[[ -z $CLAUDE && -x ~/.local/bin/claude ]] && CLAUDE=~/.local/bin/claude
if [[ -z $CLAUDE ]]; then
  ask "Claude Code is not installed. Install it with Anthropic's official installer (claude.ai/install.sh)?" \
    || die "Closy needs Claude Code: https://code.claude.com/docs/en/setup"
  curl -fsSL https://claude.ai/install.sh | bash
  CLAUDE=~/.local/bin/claude
  [[ -x $CLAUDE ]] || die "Claude Code did not install: https://code.claude.com/docs/en/troubleshoot-install"
  export PATH="$HOME/.local/bin:$PATH" # so the build records where it is
fi
ok "$("$CLAUDE" --version 2>/dev/null | head -1) at $CLAUDE"

# An API key in .env replaces the sign-in (see README); otherwise Claude Code's own login is used.
api_key_set() {
  [[ -n ${ANTHROPIC_API_KEY:-} ]] && return 0
  for f in "$ROOT/.env" ~/.config/closy/.env; do
    [[ -f $f ]] && grep -Eq '^[[:space:]]*(export[[:space:]]+)?ANTHROPIC_API_KEY[[:space:]]*=[[:space:]]*[^[:space:]#]' "$f" && return 0
  done
  return 1
}
if api_key_set; then
  ok "Claude: API key from .env"
elif "$CLAUDE" auth status --json 2>/dev/null | grep -Eq '"loggedIn"[[:space:]]*:[[:space:]]*true'; then
  ok "Claude: signed in"
else
  print "Sign in to Claude: a browser window opens (Pro, Max, Team, Enterprise or a Console account)."
  "$CLAUDE" auth login || warn "Not signed in yet. Closy shows how to sign in (Settings → Assistant)."
fi

step "Code signing"
# Silent: a keychain of Closy's own, no password prompt. Without it every update is a new app for
# macOS, and the microphone, system audio and screen recording permissions are lost each time.
scripts/make-cert.sh || warn "No signing identity: macOS will ask for the permissions again after each update."

step "Build (the first time downloads Node.js and uv, a few minutes)"
# Built aside, so a Closy that is running meanwhile keeps working until the swap below.
NEW=$ROOT/build/install/Closy.app
CLOSY_APP=$NEW scripts/build.sh

step "Install"
DEST=~/Applications/Closy.app
scripts/quit-closy.sh
mkdir -p ~/Applications
rm -rf "$DEST"
mv "$NEW" "$DEST"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
# A development build (scripts/build.sh --run) would be a second "Closy" in Spotlight and Raycast.
if [[ -d build/Closy.app ]]; then
  "$LSREGISTER" -u "$ROOT/build/Closy.app" 2>/dev/null || true
  rm -rf build/Closy.app
  ok "removed the old development build build/Closy.app, so launchers find one Closy"
fi
# Tell LaunchServices (Finder, Spotlight, Raycast) about the new copy and its icon now.
"$LSREGISTER" -f "$DEST" 2>/dev/null || true
touch "$DEST"
open "$DEST" || { sleep 1; open "$DEST"; }
ok "Closy is in ~/Applications and running."

print -P "
%BNext%b
  • Closy opens its settings the first time: create a profile (Settings → Profile → New).
  • The first start installs the speech engine (about 1.3 GB, a few minutes, once).
  • macOS asks for System Audio Recording (and the microphone, if you turn it on): allow it.
  • %B⌥⌘\\\\%b shows and hides the overlay, %B⌥⌘,%b opens the settings, Spotlight finds it as \"Closy\".
  • The eye on the overlay shows whether Closy is in your screen share (green: hidden, red: visible).
  • To update later: git pull && ./install.sh"
