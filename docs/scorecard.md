# Scorecard

One Mac: M1 Max, macOS 26, 2026-12-27. It was busy with other work, so only numbers that hardly
depend on that are compared.

## CPU work for about 9 seconds of playback, hardware decoding

Billions of instructions, including starting up: `scripts/compare-work.py FILE`, the higher of two
runs, at a load of about 25. xmc's sandboxed decoder is included. Lower is better.

| Clip | xmc direct | xmc Metal | mpv 0.42 |
|---|---|---|---|
| 4K24 HEVC, HDR10 with Dolby Vision 8.1 | 3.22 | 3.56 | 7.31 |
| 4K60 HEVC 10-bit | 4.19 | 4.33 | 7.52 |
| 1080p24 H.264 | 2.69 | 2.81 | 5.83 |

Without the sandbox, in one process, xmc direct needs 2.37, 2.97 and 2.01.

mpv ran with `--no-config --hwdec=videotoolbox --length=8.5`; xmc for 9 seconds. This is CPU work
only. It leaves out the GPU, media engine and window server, so it is **not** battery life.

## CPU use against the system's own player

Percent of one core while playing a generated 4K24 HEVC 10-bit file (25 Mbit/s, with AAC sound,
muted), two runs each, at a load of about 30: `scripts/compare-cpu.py FILE`.

| | Runs |
|---|---|
| xmc direct | 7.6, 7.7 |
| The same without the sandboxed service | 5.6, 5.4 |
| xmc Metal | 8.8, 8.9 |
| The same without the sandboxed service | 7.5, 7.3 |
| AVKit's player view | 11.3, 10.8 |

The player view uses the system's own playback, like QuickTime Player, but it is not QuickTime
Player itself. The video decoder's helper process is counted, the window server is not. xmc's window
was slightly larger. This is not battery life either.

## Not measured yet

| | What it takes |
|---|---|
| Power against QuickTime, IINA and VLC | An idle, unplugged Mac and an administrator password: `scripts/energy.sh FILE` |
| Dropped frames and startup time of the other players | An idle Mac |
| HDR brightness against QuickTime | An HDR display |
