#!/bin/bash
# Install Wilco: download the latest release, put it in Applications, and open it.
#   curl -fsSL https://raw.githubusercontent.com/StopBanning/wilco/main/install.sh | bash
# Downloaded this way, macOS does not show "Wilco.app Not Opened" (that box is for files a browser downloads).
# Read it first if you like: it only downloads Wilco from this repo's releases and copies it into Applications.
set -euo pipefail

URL="https://github.com/StopBanning/wilco/releases/latest/download/Wilco.zip"
DEST="${WILCO_DEST:-/Applications}"

say() { printf '\033[1m%s\033[0m\n' "$*"; }
fail() { printf 'Wilco install: %s\n' "$*" >&2; exit 1; }

[ "$(uname -s)" = Darwin ] || fail "Wilco runs on macOS only."
major=$(sw_vers -productVersion | cut -d. -f1)
[ "$major" -ge 15 ] || fail "Wilco needs macOS 15 or later (this Mac has $(sw_vers -productVersion))."
if [ "$major" -lt 26 ]; then
  [ "$(uname -m)" = arm64 ] || fail "On macOS $major Wilco needs an Apple silicon Mac (or update to macOS 26)."
  say "Note: on macOS $major Wilco hears you through Larynx; the setup window helps you get it."
fi

if [ ! -w "$DEST" ] && [ -z "${WILCO_DEST:-}" ]; then DEST="$HOME/Applications"; mkdir -p "$DEST"; fi

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
say "Downloading Wilco…"
curl -fsSL --retry 2 -o "$tmp/Wilco.zip" "$URL" || fail "the download failed; check the internet connection and try again."
ditto -x -k "$tmp/Wilco.zip" "$tmp/unzipped" || fail "the download was damaged; try again."
[ -x "$tmp/unzipped/Wilco.app/Contents/MacOS/Wilco" ] || fail "the download did not contain Wilco.app."
codesign --verify "$tmp/unzipped/Wilco.app" 2>/dev/null || fail "the download did not pass its signature check."

# An older copy here: quit it if it is running, and move it to the Trash (not deleted). If it was listening (its microphone
# helper runs), the new one goes on: someone may be running this with nothing but their voice.
go_on=
if [ -e "$DEST/Wilco.app" ]; then
  for app in $(pgrep -f "$DEST/Wilco.app/Contents/MacOS/"); do
    for listener in $(pgrep -P "$app"); do
      if pgrep -P "$listener" -x ears >/dev/null; then go_on="--args -goOn quiet"; fi
    done
  done
  pkill -f "$DEST/Wilco.app/Contents/MacOS/" 2>/dev/null && sleep 1 || true
  mkdir -p "$HOME/.Trash"
  mv "$DEST/Wilco.app" "$HOME/.Trash/Wilco $(date +%Y-%m-%d\ %H.%M.%S).app"
fi
ditto "$tmp/unzipped/Wilco.app" "$DEST/Wilco.app" 2>/dev/null || fail "could not copy Wilco into $DEST."

say "Wilco is in $DEST."
if [ -z "${WILCO_NO_OPEN:-}" ]; then
  open "$DEST/Wilco.app" $go_on
  say "Opening it now: the setup window takes you through the rest."
fi
