# Scorecard

One Mac: M1 Max, macOS 26, 2026-12-27. It was very busy with other work (load 300 to 470), so
only numbers that do not depend on that are compared.

## CPU work for about 9 seconds of playback, hardware decoding

Billions of instructions, including starting up (`/usr/bin/time -l`). Lower is better.

| Clip | xmc direct | xmc Metal | mpv 0.42 |
|---|---|---|---|
| 4K24 HEVC, HDR10 with Dolby Vision 8.1 | 2.44 | 2.78 | 8.15 |
| 4K60 HEVC 10-bit | 2.99 | 3.38 | 7.78 |
| 1080p24 H.264 | 2.02 | 2.26 | 6.01 |

mpv ran with `--no-config --hwdec=videotoolbox --length=8.5`; xmc for 9 seconds. This is CPU work
only. It leaves out the GPU, media engine and window server, so it is **not** battery life.

## Not measured yet

| | What it takes |
|---|---|
| Power against QuickTime, IINA and VLC | An idle, unplugged Mac and an administrator password: `scripts/energy.sh FILE` |
| Dropped frames and startup time of the other players | An idle Mac |
| HDR brightness against QuickTime | An HDR display |
