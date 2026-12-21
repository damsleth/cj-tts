#!/usr/bin/env bash
# install.sh: put speak and speak-reply on PATH and check what Speakd.app needs to run speakd.
# The daemon runs inside the app (make install-mac); an older launchd agent is removed.
# Safe to run again after moving the checkout or pulling.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CARAMEL_HOME="${CARAMEL_HOME:-$HOME/code/caramel-2}"
PYTHON="$CARAMEL_HOME/.venv/bin/python"
LABEL=no.damsleth.speakd
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
BIN="$HOME/.local/bin"

[ -x "$PYTHON" ] || { echo "install: no Caramel-2 venv at $CARAMEL_HOME; see README.md, Setup" >&2; exit 1; }
[ -x "$(command -v ffplay || echo /opt/homebrew/bin/ffplay)" ] || { echo "install: ffplay not found; brew install ffmpeg" >&2; exit 1; }
(cd "$CARAMEL_HOME" && "$PYTHON" -c 'import mlx.core, soundfile, scipy, caramel') ||
  { echo "install: the venv lacks mlx, soundfile or scipy, or caramel.py is missing; see README.md, Setup" >&2; exit 1; }

# The agent from before the daemon moved into the app: it would take the port at every login.
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
rm -f "$PLIST"

mkdir -p "$BIN"
ln -sf "$ROOT/speak" "$BIN/speak"
ln -sf "$ROOT/speak-reply" "$BIN/speak-reply"
echo "speak and speak-reply are in $BIN; the daemon runs while Speakd.app does (make install-mac)"
