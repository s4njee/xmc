#!/bin/bash
# Copy libass and every library it needs from Homebrew into Vendor/libass, with paths rewritten
# so that they find each other. Homebrew builds these for the current macOS, so a release that
# supports macOS 14 needs them built from source, like dav1d in build-ffmpeg.sh.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/Vendor/libass"
ASS="${LIBASS_PREFIX:-/opt/homebrew/opt/libass}"
[ -f "$ASS/lib/libass.dylib" ] || { echo "libass not found: brew install libass" >&2; exit 1; }
rm -rf "$OUT"
mkdir -p "$OUT/lib" "$OUT/include"
cp -RL "$ASS/include/ass" "$OUT/include/"

todo=("$(otool -D "$ASS/lib/libass.dylib" | tail -1)")
while [ ${#todo[@]} -gt 0 ]; do
  lib="${todo[0]}"; todo=("${todo[@]:1}")
  name="$(basename "$lib")"
  [ -f "$OUT/lib/$name" ] && continue
  cp -L "$lib" "$OUT/lib/$name"
  chmod u+w "$OUT/lib/$name"
  install_name_tool -id "@rpath/$name" -add_rpath @loader_path "$OUT/lib/$name" 2>/dev/null
  while read -r dep; do
    case "$dep" in
      /usr/lib/*|/System/*) continue ;;
      @*) real="$(dirname "$(readlink -f "$lib")")/$(basename "$dep")" ;;
      *) real="$dep" ;;
    esac
    [ "$(basename "$dep")" = "$name" ] && continue
    install_name_tool -change "$dep" "@rpath/$(basename "$dep")" "$OUT/lib/$name" 2>/dev/null
    todo+=("$real")
  done < <(otool -L "$lib" | tail -n +2 | awk '{print $1}')
  codesign --force --sign - "$OUT/lib/$name" 2>/dev/null
done
ln -sf "$(basename "$(otool -D "$ASS/lib/libass.dylib" | tail -1)")" "$OUT/lib/libass.dylib"
if otool -L "$OUT"/lib/*.dylib | grep -q /opt/homebrew; then echo "Some paths still point to Homebrew" >&2; exit 1; fi
echo "Installed libass and $(( $(ls "$OUT/lib" | wc -l) - 2 )) dependencies in $OUT"
