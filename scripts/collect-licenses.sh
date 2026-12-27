#!/bin/bash
# Gather the licence texts of everything in Vendor/ into the folder given as $1, with a source offer.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; OUT="$1"
mkdir -p "$OUT"
VERSION="$(sed -n 's/^VERSION=//p' "$ROOT/scripts/build-ffmpeg.sh")"
tar -xOf "$ROOT/Vendor/src/ffmpeg-$VERSION.tar.xz" "ffmpeg-$VERSION/COPYING.LGPLv2.1" > "$OUT/FFmpeg $VERSION.txt"
missing=0
declare -a listed=("FFmpeg $VERSION")
for formula in dav1d libass freetype harfbuzz fribidi libunibreak libpng glib gettext graphite2 pcre2 brotli; do
  keg="$(readlink -f "/opt/homebrew/opt/$formula" 2>/dev/null)" || { echo "No licence for $formula" >&2; missing=1; continue; }
  text="$(find "$keg" -maxdepth 1 -type f \( -iname 'COPYING*' -o -iname 'LICEN[CS]E*' -o -iname 'LICENCE*' -o -iname 'LGPL*' \) | sort)"
  # Only libintl is used. The GPL in this folder covers gettext's tools; the library is LGPL 2.1.
  [ "$formula" != gettext ] || text="$OUT/FFmpeg $VERSION.txt"
  [ -n "$text" ] || { echo "No licence file in $keg" >&2; missing=1; continue; }
  while read -r file; do printf '===== %s =====\n\n' "$(basename "$file")"; cat "$file"; echo; done <<< "$text" > "$OUT/$formula $(basename "$keg").txt"
  listed+=("$formula $(basename "$keg")")
done
{
  echo "xmc uses these libraries, each under its own licence in this folder:"; echo
  printf '  %s\n' "${listed[@]}"; echo
  echo "FFmpeg, FriBidi, GLib, gettext's libintl and Graphite2 are covered by the GNU Lesser General"
  echo "Public License. They are the separate files in Contents/Frameworks, and you may replace them"
  echo "with your own compatible builds. The exact sources, and the scripts that built them, are"
  echo "published next to every release of xmc. You can also ask for them for three years after it."
} > "$OUT/README.txt"
exit $missing
