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

## CPU use against the system's own player

Percent of one core while playing a generated 4K24 HEVC 10-bit file (25 Mbit/s, with AAC sound,
muted), two runs each, at a load of about 60: `scripts/compare-cpu.py FILE`.

| | Runs |
|---|---|
| xmc direct | 5.3, 5.5 |
| xmc Metal | 7.3, 7.4 |
| AVKit's player view | 10.7, 10.9 |

The player view uses the system's own playback, like QuickTime Player, but it is not QuickTime
Player itself. The video decoder's helper process is counted, the window server is not. xmc's window
was slightly larger. This is not battery life either.

## Not measured yet

| | What it takes |
|---|---|
| Power against QuickTime, IINA and VLC | An idle, unplugged Mac and an administrator password: `scripts/energy.sh FILE` |
| Dropped frames and startup time of the other players | An idle Mac |
| HDR brightness against QuickTime | An HDR display |
