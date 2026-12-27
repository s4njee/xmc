#!/bin/bash
# Compare the power drawn while different players show the same file, in full (CPU, GPU, media
# engine and window server). Needs an administrator password, because only powermetrics can tell.
# Usage: scripts/energy.sh FILE [seconds]    Quit everything else first, and unplug the Mac.
set -euo pipefail
cd "$(dirname "$0")/.."
FILE="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"; TIME="${2:-60}"
sudo -v
measure() { # name, then the command that starts the player
  local name="$1"; shift
  "$@" >/dev/null 2>&1 & local pid=$!
  sleep 8 # opening the file and showing the controls
  sudo powermetrics -n 1 -i $((TIME * 1000)) --samplers cpu_power 2>/dev/null |
    awk -v n="$name" '/^CPU Power/ {c=$3} /^GPU Power/ {g=$3} /^Combined Power/ {t=$(NF-1)} END {printf "%-14s cpu %6d mW  gpu %6d mW  together %6d mW\n", n, c, g, t}'
  kill $pid 2>/dev/null || true; wait $pid 2>/dev/null || true
  sleep 4
}
measure "nothing" sleep 1000
measure "xmc direct" build/xmc.app/Contents/MacOS/xmc --mute --direct --exit-after 1000 "$FILE"
measure "xmc metal" build/xmc.app/Contents/MacOS/xmc --mute --metal --exit-after 1000 "$FILE"
[ -x /opt/homebrew/bin/mpv ] && measure "mpv" /opt/homebrew/bin/mpv --no-config --mute --hwdec=auto-safe --loop "$FILE"
[ -d /Applications/IINA.app ] && measure "IINA" /Applications/IINA.app/Contents/MacOS/iina-cli --keep-running --mpv-mute=yes "$FILE"
[ -d /Applications/VLC.app ] && measure "VLC" /Applications/VLC.app/Contents/MacOS/VLC --no-audio --loop "$FILE"
echo "QuickTime cannot be started muted from a script. Play the file there yourself, then run:"
echo "  sudo powermetrics -n 1 -i $((TIME * 1000)) --samplers cpu_power"
