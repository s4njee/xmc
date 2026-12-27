<div align="center">

<img src="docs/icon.png" width="128" alt="xmc icon">

# xmc

**A native media player for macOS, built on Metal, FFmpeg and Swift.**

[![CI](https://github.com/s4njee/xmc/actions/workflows/ci.yml/badge.svg)](https://github.com/s4njee/xmc/actions/workflows/ci.yml)
![Status: early development](https://img.shields.io/badge/status-early%20development-orange)
![macOS 14+](https://img.shields.io/badge/macOS-14%2B-black?logo=apple)
![Apple silicon](https://img.shields.io/badge/Apple%20silicon-arm64-black)
![Swift 5.9](https://img.shields.io/badge/Swift-5.9-F05138?logo=swift&logoColor=white)
![Renderer: Metal](https://img.shields.io/badge/renderer-Metal-8A8A8F)
![FFmpeg 9 LGPL](https://img.shields.io/badge/FFmpeg-9%20LGPL-007808?logo=ffmpeg&logoColor=white)

[How it differs](#how-it-differs-from-iina-and-vlc) · [Features](#features) · [Build](#build) · [Shortcuts](#shortcuts) · [Roadmap](plan.md)

</div>

xmc plays the formats FFmpeg can read, through a renderer written only for the Mac. It aims for
little CPU work, even frame pacing, correct HDR, and the system features you expect from a Mac app.

> [!NOTE]
> xmc is young. There is no signed download yet, so you build it yourself. If you need a player
> that has proven itself for years, use IINA or VLC.

## How it differs from IINA and VLC

[IINA](https://iina.io) is a polished Mac interface on top of the mpv engine.
[VLC](https://www.videolan.org/vlc/) is one engine for nearly every platform. xmc is neither a front
end nor a port: it has its own engine, clock and renderer, and shares only FFmpeg's demuxers and
decoders with them.

| | xmc | IINA | VLC |
|---|---|---|---|
| Playback engine | Its own, in Swift | mpv | libVLC |
| Platforms | macOS on Apple silicon | macOS | Windows, Linux, macOS, iOS, Android and more |
| Video output | Its own Metal renderer, or the system video layer to save energy | mpv's | Its own output modules |
| Can be embedded in other apps | Swift package and a small C interface | No, it is an app (mpv has libmpv) | libVLC |
| Extensions | Metal shaders for the picture | JavaScript plugins and a plugin store | Extensions and skins |
| Online video sites, subtitle search | No | Yes, with official plugins | – |
| DVD and other discs | No | – | Yes |
| Maturity | Early development | Established | Established, over two decades |

A dash means that we did not check it. Sources: [IINA's README](https://github.com/iina/iina) and
[release notes](https://github.com/iina/iina/releases), and
[VLC's feature list](https://www.videolan.org/vlc/features.html), December 2026.

### What xmc does differently

- **Two ways to the screen, switched live.** On battery, frames go straight to macOS's own video
  layer. As soon as you zoom, adjust the picture or load a shader, xmc's Metal renderer takes over
  without a gap in the picture or sound.
- **Less CPU work.** With hardware decoding, xmc needed about half the CPU instructions of mpv,
  the engine inside IINA, on the same clips:

  | Clip, about 9 seconds | xmc, saving energy | xmc, Metal | mpv 0.42 |
  |---|---|---|---|
  | 4K24 HEVC, HDR | 3.2 billion | 3.6 billion | 7.3 billion |
  | 4K60 HEVC 10-bit | 4.2 billion | 4.3 billion | 7.5 billion |
  | 1080p24 H.264 | 2.7 billion | 2.8 billion | 5.8 billion |

  This is one M1 Max and CPU work only: not battery life. IINA and VLC
  themselves were not measured. Method and limits: [scorecard](docs/scorecard.md).
- **Timing on the display's clock.** Frames are scheduled with `CAMetalDisplayLink` against a
  smoothed audio clock, and the statistics overlay shows the judder that is left.
- **HDR handled in one place.** PQ, HLG and Dolby Vision profile 5 are converted to light and rolled
  off to the brightness the display has at that moment, also on SDR displays.
- **Files are kept at a distance.** Media files come from strangers. xmc reads and decodes them in a
  [sandboxed process](docs/decisions.md) that sees only the open file and has no network. If a file
  crashes it, playback continues after a moment.
- **Checked against the maths.** Colour conversion, scaling, tone mapping and seeking are tested
  against reference formulas and exact frame times, not only by eye.

### Choose something else if you want

- **IINA:** streaming sites, plugins, subtitle search, or a mature Mac player today.
- **VLC:** discs, or the same player on every device.

## Features

- **Formats:** what FFmpeg reads, including MKV, MP4, WebM, MPEG-TS, AVI, H.264, HEVC, VP9, AV1 and
  ProRes. VideoToolbox decodes in hardware, with automatic fallback to software.
- **Picture:** Lanczos, bicubic or bilinear scaling, dithering, deinterlacing, rotation, zoom, crop,
  picture adjustments remembered per file, and [your own Metal shaders](shaders/sharpen.metal).
- **HDR:** HDR10, HLG, and Dolby Vision profile 5. Profile 8 plays its HDR10 base layer.
- **Sound:** up to 7.1, 0.25× to 4× speed with natural pitch, track switching, delay.
- **Subtitles:** SRT, WebVTT, ASS, PGS and VobSub, embedded or next to the file, with colour emoji,
  also in the Picture in Picture window.
- **Network:** HTTP(S) files and HLS, with buffering and reconnecting.
- **Mac:** Picture in Picture, Now Playing and media keys, full screen, seek previews, chapters,
  resume, and playlists from a folder.

### Known limits

- HDR has been verified by calculation, not yet on an HDR display.
- No Dolby Digital or DTS passthrough to a receiver.
- `.m3u8` playlists saved on the Mac don't open; streaming them from their address works.

## Build

You need an Apple silicon Mac with macOS 14 or later, Xcode, and [Homebrew](https://brew.sh).

```bash
git clone https://github.com/s4njee/xmc.git
cd xmc
brew install ffmpeg libass
scripts/build-app.sh
open build/xmc.app
```

Homebrew's FFmpeg is fine for your own use, but it is under the GPL. To build an app you can pass on:

```bash
brew install dav1d libass pkgconf
scripts/build-ffmpeg.sh      # LGPL build of FFmpeg, downloaded from ffmpeg.org
scripts/bundle-libass.sh
scripts/release.sh 0.1.0     # disk image in build/, signed ad hoc unless you set SIGN_IDENTITY
```

Libraries copied from Homebrew only run on the macOS version they were built for, or later.

### Test

```bash
scripts/make-samples.sh      # generates test clips, about 260 MB
swift test
```

## Shortcuts

All of them can be changed in Settings.

| Key | Action | Key | Action |
|---|---|---|---|
| Space | Play or pause | `f` | Full screen |
| ← → | 5 seconds back or forward | `p` | Picture in Picture |
| ⇧← ⇧→ | 1 minute back or forward | `v` | Fill the window |
| `,` `.` | Previous or next frame | `i` | Statistics |
| `[` `]` `\` | Slower, faster, normal speed | `s` / `a` | Next subtitle or audio track |
| ⇞ ⇟ | Previous or next chapter | `g` `h` | Subtitles earlier or later |
| ⌘← ⌘→ | Previous or next file | `j` `k` | Audio earlier or later |
| ↑ ↓ `m` | Volume, mute | ⇧⌘S | Screenshot |
| `c` | Next crop shape | ⌘0 | Reset zoom and crop |

On a trackpad, swipe sideways to seek, up and down for the volume, and pinch to zoom.

## Inside

| Module | Contents |
|---|---|
| `XMCCore` | Demuxing, decoding, audio output, clock, subtitles, player state |
| `XMCRender` | Metal renderer, low-power path, display-link view |
| `XMCApp` | Window, controls, menus, settings, command line |
| `XMCEmbed`, `CXMC` | C interface for other programs |
| `CFFmpeg`, `CAss`, `CAudioRing` | Small C layers over FFmpeg and libass, and the lock-free audio buffer |
| `XMCDecoder` | The sandboxed service in which the app runs `XMCCore`'s demuxing, decoding and subtitles |
| `XMCFuzz` | Feeds damaged files to the demuxer and decoders |

More: [plan and status](plan.md) · [decisions](docs/decisions.md) · [embedding](docs/api.md) ·
[scorecard](docs/scorecard.md) · [dependency licences](LICENSES.md)

## Licence

No licence has been chosen for xmc's own code yet, so for now all rights are reserved. Its
dependencies have [licences of their own](LICENSES.md).

xmc is not affiliated with IINA, mpv, VideoLAN or FFmpeg.
