#!/bin/bash
# Build the pinned FFmpeg as LGPL dynamic libraries into Vendor/ffmpeg.
# Downloads the source from ffmpeg.org on first use, or uses the tarball given as $1.
# AV1 needs dav1d (BSD-2-Clause): FFmpeg's own AV1 decoder only works with AV1 hardware, which
# M1 and M2 Macs lack. It is taken from Homebrew and bundled next to FFmpeg. Homebrew builds it
# for the current macOS, so a release that supports macOS 14 needs dav1d built from source.
set -euo pipefail
VERSION=9.0.2
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PREFIX="$ROOT/Vendor/ffmpeg"
CACHE="$ROOT/Vendor/src"
HASHFILE="$ROOT/scripts/ffmpeg-$VERSION.sha256"
TARBALL="${1:-$CACHE/ffmpeg-$VERSION.tar.xz}"
DAV1D="${DAV1D_PREFIX:-/opt/homebrew/opt/dav1d}"
[ -f "$DAV1D/lib/pkgconfig/dav1d.pc" ] || { echo "dav1d not found: brew install dav1d" >&2; exit 1; }
mkdir -p "$CACHE"

[ -f "$TARBALL" ] || curl -fL --proto '=https' -o "$TARBALL" "https://ffmpeg.org/releases/ffmpeg-$VERSION.tar.xz"

ACTUAL="$(shasum -a 256 "$TARBALL" | cut -d' ' -f1)"
if [ -f "$HASHFILE" ]; then
  [ "$ACTUAL" = "$(cat "$HASHFILE")" ] || { echo "SHA-256 mismatch for $TARBALL" >&2; exit 1; }
else
  echo "$ACTUAL" > "$HASHFILE"
  echo "Recorded SHA-256 $ACTUAL. Check it against the release signature before trusting it."
fi

# FFmpeg's makefiles cannot handle spaces in paths, so build and stage in a temp folder.
WORK="$(mktemp -d "${XMC_BUILD_TMP:-/tmp}/xmc-ffmpeg.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
tar -xf "$TARBALL" -C "$WORK" --strip-components 1
cd "$WORK"
# No --enable-gpl and no --enable-nonfree: that is what keeps this build LGPL.
PKG_CONFIG_PATH="$DAV1D/lib/pkgconfig" ./configure --prefix="$WORK/out" --install-name-dir=@rpath \
  --enable-shared --disable-static --disable-programs --disable-doc --disable-debug \
  --disable-avdevice --disable-autodetect \
  --disable-filters --enable-filter=abuffer,abuffersink,atempo,aformat,aresample,anull \
  --enable-filter=buffer,buffersink,bwdif,format,scale,null \
  --enable-videotoolbox --enable-audiotoolbox --enable-securetransport --enable-zlib --enable-bzlib --enable-libdav1d \
  --extra-cflags=-mmacosx-version-min=14.0 --extra-ldflags=-mmacosx-version-min=14.0
grep -q '^#define CONFIG_GPL 0' config.h && grep -q '^#define CONFIG_NONFREE 0' config.h \
  || { echo "This is not an LGPL configuration" >&2; exit 1; }
make -j"${JOBS:-$(( $(sysctl -n hw.ncpu) - 2 ))}"
make install
# Make every library find its neighbours through @rpath, including dav1d.
OLD="$(otool -D "$DAV1D/lib/libdav1d.dylib" | tail -1)"
NAME="$(basename "$OLD")"
cp -L "$DAV1D/lib/$NAME" "out/lib/$NAME"
chmod u+w "out/lib/$NAME"
install_name_tool -id "@rpath/$NAME" "out/lib/$NAME"
for lib in out/lib/*.dylib; do
  [ -L "$lib" ] && continue
  install_name_tool -change "$OLD" "@rpath/$NAME" -add_rpath @loader_path "$lib"
  codesign --force --sign - "$lib"
done
rm -rf "$PREFIX"
mkdir -p "$PREFIX"
cp -R out/include out/lib "$PREFIX/"
echo "Installed LGPL FFmpeg $VERSION in $PREFIX"
