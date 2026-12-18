#!/usr/bin/env bash
# install.sh: run speakd as a launchd agent (starts at login, restarts if it dies) and put
# speak and speak-reply on PATH. Safe to run again after moving the checkout or pulling.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CARAMEL_HOME="${CARAMEL_HOME:-$HOME/code/caramel-2}"
[ -d "$CARAMEL_HOME" ] || { echo "install: no Caramel-2 checkout at $CARAMEL_HOME; see README.md, Setup" >&2; exit 1; }
CARAMEL_HOME="$(cd "$CARAMEL_HOME" && pwd)"  # launchd starts in /, so the plist needs the absolute path
PYTHON="$CARAMEL_HOME/.venv/bin/python"
unset SPEAKD_URL  # a development daemon's address must not answer the check at the end
LABEL=no.damsleth.speakd
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
BIN="$HOME/.local/bin"

[ -x "$PYTHON" ] || { echo "install: no Caramel-2 venv at $CARAMEL_HOME; see README.md, Setup" >&2; exit 1; }
FFPLAY="$(command -v ffplay || echo /opt/homebrew/bin/ffplay)"
[ -x "$FFPLAY" ] || { echo "install: ffplay not found; brew install ffmpeg" >&2; exit 1; }
(cd "$CARAMEL_HOME" && "$PYTHON" -c 'import mlx.core, soundfile, scipy, caramel') ||
  { echo "install: the venv lacks mlx, soundfile or scipy, or caramel.py is missing; see README.md, Setup" >&2; exit 1; }

mkdir -p "$(dirname "$PLIST")" "$BIN" "$HOME/Library/Logs"
cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array><string>$PYTHON</string><string>$ROOT/speakd.py</string></array>
  <key>EnvironmentVariables</key><dict>
    <key>CARAMEL_HOME</key><string>$CARAMEL_HOME</string>
    <key>PATH</key><string>$(dirname "$FFPLAY"):/usr/bin:/bin:/usr/sbin:/sbin</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/speakd.log</string>
</dict>
</plist>
PLIST

# bootout returns before the old service is gone; bootstrap fails with error 5 until it is.
if launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null; then
  while launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1; do sleep 0.2; done
fi
launchctl bootstrap "gui/$(id -u)" "$PLIST"
ln -sf "$ROOT/speak" "$BIN/speak"
ln -sf "$ROOT/speak-reply" "$BIN/speak-reply"

for _ in $(seq 50); do
  if "$ROOT/speak" --status >/dev/null 2>&1; then
    echo "speakd is up: $("$ROOT/speak" --status)"
    exit 0
  fi
  sleep 0.2
done
echo "install: speakd did not answer; see ~/Library/Logs/speakd.log" >&2
exit 1
