# Dependency licences

| Dependency | Use | Licence | Obligations when distributing |
|---|---|---|---|
| FFmpeg 9.0.2, built by `scripts/build-ffmpeg.sh` | Demuxing, decoding, resampling | LGPL 2.1 or later (no `--enable-gpl`, `--enable-version3` or `--enable-nonfree`) | Ship as replaceable dynamic libraries, include the licence text, offer the exact source and build script |
| FFmpeg from Homebrew | Development fallback only | GPL 3 (built with `--enable-gpl --enable-version3`, x264, x265) | **Never ship it.** Distributing an app linked to it would put the whole app under the GPL |
| dav1d 1.5 (from Homebrew, bundled by `scripts/build-ffmpeg.sh`) | AV1 software decoding | BSD-2-Clause | Include the copyright notice and licence text |
| libass 0.17 (this row and the next from Homebrew, bundled by `scripts/bundle-libass.sh`) | Subtitle rendering | ISC | Include the copyright notice |
| FreeType, HarfBuzz, libunibreak, libpng, Brotli, PCRE2 | Used by libass | FreeType licence, MIT-style, zlib, libpng, MIT, BSD-3-Clause | Include the notices |
| FriBidi, GLib, libintl (gettext), Graphite2 | Used by libass and HarfBuzz | LGPL 2.1 or later (Graphite2 also offers MPL) | Same as FFmpeg: replaceable dynamic libraries, licence text, source offer. A HarfBuzz built without GLib and Graphite2 would drop three of them |
| Apple frameworks | Metal, AVFoundation, CoreVideo, AppKit | Part of macOS | None |

**D2 (LGPL FFmpeg, dynamically linked) and D7 (notarized direct download) are compatible.**
The app bundle loads FFmpeg from `Contents/Frameworks`. Under the hardened runtime, library
validation would reject a library the user has replaced, which would undercut the LGPL's right to
swap it. The app is therefore signed with the `com.apple.security.cs.disable-library-validation`
entitlement, and an app with a replaced library has been checked to start and play.

Codec patents (HEVC, AAC, AC-3 and others) are separate from copyright licences and are not
covered here. Get legal advice before a commercial release.
