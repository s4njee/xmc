# xmc — plan

A first-class media player for macOS: plays what mpv and VLC play, but looks, feels and sips power like a native Apple app.

## Goal

Beat mpv/IINA and VLC **on the Mac** in the places they are weakest:

1. **Power** — battery life within reach of QuickTime for plain playback.
2. **HDR and colour** — correct EDR output on built-in XDR panels and external HDR displays.
3. **Frame pacing** — no judder on ProMotion or fixed-rate displays.
4. **Native integration** — Picture in Picture, Now Playing, media keys, AirPlay audio.

Format coverage should match FFmpeg's; rendering quality should be close to mpv's defaults.

## Non-goals (for now)

- Cross-platform support.
- Media library, metadata scraping, or streaming-service integration.
- DVD/Blu-ray menus, DRM content.
- Matching mpv's full scripting and user-shader ecosystem.

## Default decisions

These are choices made to get the plan started. Each is cheap to change now and expensive later. D1 is confirmed; D2–D7 are still defaults.

| # | Decision | Default | Why | Alternative |
|---|---|---|---|---|
| D1 | Graphics API | **Metal**, not Vulkan — confirmed 2026-12-27 | Vulkan on macOS runs through MoltenVK; it has no Vulkan Video and weaker HDR/pacing control, which defeats goals 1–3 | Vulkan via MoltenVK if portability matters more than Mac quality |
| D2 | Demux/decode | FFmpeg (LGPL build, dynamically linked) | Only realistic way to get broad format coverage | AVFoundation only (far fewer formats) |
| D3 | Hardware decode | VideoToolbox through FFmpeg's hwaccel | Zero-copy `CVPixelBuffer` output feeds both render paths | Direct VideoToolbox sessions |
| D4 | Language | Swift for app and core, thin C shim over FFmpeg | Best access to AppKit, Metal, AVFoundation | C++ or Rust core with a Swift shell |
| D5 | Rendering library | Own Metal shaders; no libplacebo | libplacebo has no Metal backend | Port or wrap libplacebo later |
| D6 | Minimum OS | macOS 14, Apple Silicon first | `CAMetalDisplayLink` and modern EDR APIs | macOS 13 with `CVDisplayLink` fallback |
| D7 | Distribution | Notarized direct download, Sparkle updates | App Store sandbox and LGPL linking add friction | Mac App Store |

## Architecture sketch

```
file/URL ─▶ demuxer ─▶ packet queues ─┬▶ video decoder (VideoToolbox | software) ─▶ frame queue ─┐
            (libavformat)             ├▶ audio decoder ─▶ resampler ─▶ audio renderer (master clock)
                                      └▶ subtitle decoder ─▶ libass                              │
                                                                                                 ▼
                                             ┌── direct path: AVSampleBufferDisplayLayer (low power, PiP)
                        presentation switch ─┤
                                             └── Metal path: CAMetalLayer + shaders (scaling, tone map, effects)
```

Every video frame is an IOSurface-backed `CVPixelBuffer`, whether decoded in hardware or software, so either presentation path can take it without a copy.

## Milestones

| Milestone | Outcome | Epics |
|---|---|---|
| M1 — Plays a file | Opens a local file, video and audio in sync, pause and quit | E0, E1 (part), E2 (part), E4 (part) |
| M2 — Daily driver | Seeking, subtitles, track selection, real UI, hardware decode | E1, E2, E4, E6, E7 (part), E8 (part) |
| M3 — Better than mpv on a Mac | HDR, low-power path, PiP, measured against QuickTime/IINA | E3, E5, E7, E12 |
| M4 — Shippable | Signed, notarized, auto-updating, robust on a wide corpus | E8, E11 |
| M5 — Stretch | Interpolation, upscaling, embeddable library | E9, E10 |

### Status (2026-12-27)

M1 is done. M2 and M3 are written and tested, apart from checks that need other hardware, an idle
Mac or a person. M4 needs decisions and accounts. "Tested" means an automated test covers it.
Decisions with their measurements are in [docs/decisions.md](docs/decisions.md).

| Story | Status |
|---|---|
| E0.1 to E0.4, E0.6 | Done. A Swift package plus `scripts/build-app.sh`, not an Xcode project. dav1d and libass come from Homebrew and need macOS 26, so a macOS 14 release needs them built from source |
| E0.5 CI | Runs the tests that need no display or sound device. Open: blocking merges, a repository setting |
| E1.1 to E1.5 | Done and tested, including hardware failing mid-file. M1 Max has no AV1 hardware, so AV1 uses dav1d. A 2-hour film (640×360, volume at zero, pictures taken on time but not drawn) at normal speed grew memory by 3 MB, and none of its 172,560 pictures was more than 31 ms late. At 4x speed memory also grew by 3 MB. In the first of two such runs one picture came 1.2 s late, on a heavily loaded Mac; in the second none of 155,950 was over 0.1 s late. 4K HEVC 10-bit takes less CPU than the system's own player, see the [scorecard](docs/scorecard.md) |
| E1.6 | Decided: keep our own clock |
| E1.7 to E1.11 | Done and tested |
| E2.1 to E2.10 | Done; colours, scaling and dithering tested against reference values. Moving between a 165 Hz and a 60 Hz display is tested, and that decoded pictures share their memory with the GPU. Ten minutes of 24 fps on the 165 Hz display: no frame dropped, but on this busy Mac about one in five changed a refresh (6 ms) early or late, although the planned times were even. On the 60 Hz display 0.1% were uneven. Open: the 165 Hz run on an idle Mac |
| E3.1 to E3.7 | Done; tone mapping, HLG and Dolby Vision profile 5 tested by calculation, profile 8.1 on a real film. Open: every check on an HDR display, and a real profile 5 file |
| E4.1, E4.2, E4.5, E4.7 | Done and tested, without an underrun in a 2-hour film, at normal speed and at 4x |
| E4.3, E4.4 | Tested with a simulated device change. Open: real headphones and AirPods |
| E4.6 | 5.1 and 7.1 output tested offline. Open: a real receiver. Bitstream passthrough is not written |
| E5.1 to E5.3, E5.6 | Done and tested. Rotated and Dolby Vision profile 5 video always uses the Metal path |
| E5.4, E5.5 | `scripts/energy.sh` is written, never run: it needs an administrator password and an idle Mac |
| E6.1 to E6.4, E6.6, E6.7 | Done and tested. After a seek, subtitles from the 10 seconds before are read again; not for network files or broadcast recordings |
| E6.5 | Done and tested, for eight other scripts and for emoji. libass cannot draw Apple's colour font, so it lays out a square and the system draws the emoji there, upright and without an outline |
| E7.1 to E7.3, E7.5, E7.8 to E7.12 | Done; the logic, commands and controls are tested |
| E7.4, E7.7 | Written. Open: a notched display, real media keys and AirPods |
| E7.6 | Done and tested. Subtitles are put into the frames while the window is open, 4 ms for a 4K frame |
| E7.13 | Not checked: needs an AirPlay device |
| E8.1 to E8.4 | Done and tested: HTTP, HLS, dropped connections, a server that goes away, files still being written, 8K, and a 120 GB file |
| E8.5 | `XMCFuzz` found no crash in about 18,000 damaged files. `.github/workflows/fuzz.yml` runs it for 30 minutes every night once it is on `main`. Open: a first night |
| E8.6 | Decided: go, before 1.0 |
| E8.7, E8.8 | Done and tested. The app reads, decodes and draws subtitles in a sandboxed service: `scripts/check-sandbox.py` checks its limits, its recovery and that every film gets a new process, in the built app, and the player and format tests run through it as well. It costs about 2% of a core more. Open: signing with a Developer ID, with the rest of E11.1 |
| E9.1 | Done: Apple's frame processors are not worth it now |
| E9.2, E9.3 | Not built, because of E9.1 |
| E9.4, E9.5 | Done and tested |
| E10.1 to E10.3 | Done: Swift package, C interface, two examples |
| E11.1 | `scripts/release.sh` makes a disk image, tested with ad hoc signing. Open: a Developer ID and notarization |
| E11.2 | Not started: Sparkle needs a place to publish updates and a signing key |
| E11.3 | Opt-in, and local: the app offers to show the report macOS wrote. Nothing is uploaded |
| E11.4 | Done: libraries can be replaced (tested), licence texts are in the app. Open: publishing the sources with a release |
| E11.5 | Not started: needs a signed release |
| E11.6 | Decided: no |
| E12.1 to E12.3 | `scripts/jitter.py`, the colour tests and `scripts/bench.sh`. Open: a first benchmark on an idle Mac |
| E12.4 | Started in [docs/scorecard.md](docs/scorecard.md): CPU work against mpv only |

---

## Epics and stories

Story IDs are `E<epic>.<n>`. Each has a "Done when" acceptance check.

### E0 — Foundation

- **E0.1 Repository and build.** Swift package with `XMCCore`, `XMCRender` and `XMCApp` targets, plus a script that assembles the app bundle. *Done when:* a clean checkout builds with one command.
- **E0.2 FFmpeg dependency.** Scripted LGPL build of FFmpeg as dynamic frameworks (arm64), pinned version. *Done when:* the app links, launches and prints `av_version_info()`; no GPL or nonfree components are enabled.
- **E0.3 C shim.** Small C module exposing the FFmpeg calls and structs Swift cannot use directly. *Done when:* Swift can open a file and read stream info.
- **E0.4 Test media corpus.** Curated set of samples (codecs, containers, HDR, odd frame rates, broken files), fetched by script, not committed. *Done when:* corpus manifest exists with expected properties for each file.
- **E0.5 CI.** Build and unit tests on every push. *Done when:* a failing test blocks merge.
- **E0.6 Licence audit.** Record the licence of every dependency and the obligations for distribution. *Done when:* `LICENSES.md` exists and D2/D7 are confirmed compatible.

### E1 — Playback core

- **E1.1 Demux thread.** Read packets into bounded per-stream queues with back-pressure. *Done when:* a 2-hour file demuxes with flat memory.
- **E1.2 Software video decode.** Decode into pooled IOSurface-backed `CVPixelBuffer`s. *Done when:* H.264 8-bit decodes without per-frame allocation.
- **E1.3 VideoToolbox decode.** Hardware path for H.264, HEVC, VP9, AV1 and ProRes where the machine supports it. *Done when:* 4K HEVC 10-bit plays with CPU use comparable to QuickTime.
- **E1.4 Fallback.** Automatic switch to software when hardware decode fails or is unsupported. *Done when:* an AV1 file plays on a Mac without AV1 hardware.
- **E1.5 Clock and A/V sync.** Audio is master; video frames are scheduled against it; late frames drop, early frames wait. *Done when:* sync stays within ±20 ms over a 2-hour file.
- **E1.6 Spike: `AVSampleBufferRenderSynchronizer` as the clock.** Evaluate it against a hand-rolled clock, since it also drives the direct path and AirPlay audio. *Done when:* a written recommendation with measurements.
- **E1.7 Pause, resume, frame step.** *Done when:* stepping forward and back lands on the exact adjacent frame.
- **E1.8 Seeking.** Fast keyframe seek while dragging, exact seek on release; queues flush cleanly. *Done when:* 100 random seeks never hang, desync or show a stale frame.
- **E1.9 Playback speed.** 0.25×–4× with pitch-corrected audio. *Done when:* sync holds at every speed.
- **E1.10 End of file and errors.** Clean EOF, truncated files, and mid-stream decode errors. *Done when:* no crash or hang across the "broken" part of the corpus.
- **E1.11 Player state machine.** One observable state model (idle, loading, playing, paused, seeking, ended, failed) used by the UI. *Done when:* UI never polls the core.

### E2 — Metal renderer

- **E2.1 Layer and device setup.** `CAMetalLayer` in an AppKit view, resize and display-change handling. *Done when:* window moves between displays without glitches.
- **E2.2 Zero-copy textures.** Map `CVPixelBuffer` planes to Metal textures through `CVMetalTextureCache`. *Done when:* Instruments shows no per-frame pixel copy.
- **E2.3 YUV to RGB.** Correct matrix (BT.601/709/2020), range (limited/full) and chroma siting taken from stream metadata. *Done when:* test patterns match reference values within 1 code value.
- **E2.4 Pixel format coverage.** 8/10/12-bit, 4:2:0/4:2:2/4:4:4, planar and biplanar, alpha. *Done when:* every format in the corpus renders correctly.
- **E2.5 Scaling.** Bilinear baseline, then bicubic and Lanczos for luma and chroma, with proper downscaling (no aliasing). *Done when:* zone-plate test shows no moiré when downscaling 4K to 1080p.
- **E2.6 Dithering.** Dither when output depth is lower than source depth. *Done when:* no banding on a 10-bit gradient shown on an 8-bit display.
- **E2.7 Frame pacing.** Present on `CAMetalDisplayLink` with target presentation times; handle ProMotion and 24/25/50/60 fps content. *Done when:* 24 fps content on a 120 Hz display shows zero repeated-frame irregularities in the stats overlay over 10 minutes.
- **E2.8 Aspect, rotation, crop.** Honour sample aspect ratio, display matrix rotation and user crop/zoom. *Done when:* rotated phone video and anamorphic files display correctly.
- **E2.9 Deinterlacing.** Detect interlaced content and deinterlace (bwdif-class quality). *Done when:* interlaced broadcast sample shows no combing.
- **E2.10 Stats overlay.** On-screen decode time, render time, dropped/late frames, queue depths, active path. *Done when:* toggled by a key and accurate.

### E3 — HDR and colour

- **E3.1 SDR colour management.** Tag the layer colour space and convert from source primaries to the display. *Done when:* BT.709 content matches QuickTime on a P3 display.
- **E3.2 HDR10 (PQ) output.** Extended dynamic range output with mastering metadata. *Done when:* HDR10 sample on an XDR display matches QuickTime in highlight brightness.
- **E3.3 HLG output.** *Done when:* HLG broadcast sample renders correctly on HDR and SDR displays.
- **E3.4 Tone mapping.** HDR to SDR, and HDR to a display with limited headroom, using current EDR headroom. *Done when:* no clipped highlights or washed-out mids on an SDR display.
- **E3.5 Headroom changes.** React when the system changes available headroom (brightness, battery, display switch). *Done when:* no visible jump while changing brightness.
- **E3.6 Dolby Vision (profiles 5 and 8).** Apply reshaping metadata, or fall back to the HDR10 base layer. *Done when:* a profile 5 file no longer shows purple/green colours.
- **E3.7 Screenshots.** Save the current frame at source resolution with the correct colour profile embedded. *Done when:* HDR and SDR screenshots look right in Preview.

### E4 — Audio

- **E4.1 Output.** Play decoded audio through the chosen output API with a reliable playback clock. *Done when:* no underruns over a 2-hour file.
- **E4.2 Resampling and layout.** Convert sample format, rate and channel layout to what the device accepts. *Done when:* 5.1 and 7.1 files downmix correctly on stereo output.
- **E4.3 Device changes.** Survive headphones plugged in, Bluetooth connect/disconnect, sample-rate changes. *Done when:* playback continues within 1 second and stays in sync.
- **E4.4 Bluetooth latency compensation.** Use reported output latency in the clock. *Done when:* lip sync is correct on AirPods.
- **E4.5 Volume, mute, audio delay.** *Done when:* user delay offset applies without a glitch.
- **E4.6 Multichannel and passthrough.** Native multichannel output; bitstream passthrough for AC-3/E-AC-3 over HDMI. *Done when:* a receiver reports the correct format.
- **E4.7 Track switching.** Change audio track during playback. *Done when:* switch completes in under 500 ms without desync.

### E5 — Low-power direct path

- **E5.1 Direct presentation.** Enqueue decoded frames to `AVSampleBufferDisplayLayer` with correct timing and colour tags. *Done when:* a file plays end to end with the Metal path disabled.
- **E5.2 Path switching.** Choose direct or Metal per session and switch live when the user enables processing that needs shaders. *Done when:* switching shows no black frame or sync jump.
- **E5.3 Subtitles on the direct path.** Render subtitles in a separate overlay layer so text subs do not force the Metal path. *Done when:* SRT subs display while the stats overlay still reports "direct".
- **E5.4 Energy benchmark.** Scripted `powermetrics` comparison against QuickTime, IINA and VLC for 1080p H.264, 4K HEVC HDR and AV1. *Done when:* results are reproducible and checked in.
- **E5.5 Power target.** *Done when:* direct-path package power is within 15% of QuickTime on the benchmark set.
- **E5.6 Metal path efficiency.** Skip redundant passes, avoid rendering when paused or occluded, respect Low Power Mode. *Done when:* paused or hidden window uses near-zero GPU.

### E6 — Subtitles

- **E6.1 Text subtitles.** SRT, WebVTT and embedded text tracks rendered through libass. *Done when:* timing is frame-accurate.
- **E6.2 ASS/SSA styling.** Full styled rendering, including embedded MKV font attachments. *Done when:* a typeset anime sample matches mpv output.
- **E6.3 Bitmap subtitles.** PGS and VobSub. *Done when:* Blu-ray rip subs display at the correct position and scale.
- **E6.4 External files.** Auto-load matching subtitle files and accept drag-and-drop. *Done when:* `movie.en.srt` next to `movie.mkv` loads automatically.
- **E6.5 Font fallback.** Missing glyphs resolve through system fonts (CJK, Arabic, emoji). *Done when:* no tofu boxes in the multilingual sample.
- **E6.6 HDR subtitle brightness.** Keep subtitles at a comfortable SDR-white level over HDR video. *Done when:* subs are not blinding on an XDR display.
- **E6.7 User controls.** Track selection, delay, size, position, style override for text subs. *Done when:* settings persist per user.

### E7 — App and native integration

- **E7.1 Window and opening files.** Open by menu, drag-and-drop, Finder "Open With", and URL. *Done when:* registered file types open from Finder.
- **E7.2 Transport controls.** Auto-hiding control bar with play/pause, scrubber, time, volume, track menus. *Done when:* controls hide after inactivity and never cover subtitles when visible.
- **E7.3 Keyboard and trackpad.** Configurable shortcuts; scroll and pinch gestures for seek, volume, zoom. *Done when:* defaults are documented and rebinding works.
- **E7.4 Fullscreen.** Native fullscreen with correct behaviour on notched displays and multiple monitors. *Done when:* video does not sit under the notch unless the user asks.
- **E7.5 Seek preview thumbnails.** Hover the scrubber to see a frame. *Done when:* preview appears within 150 ms and does not disturb playback.
- **E7.6 Picture in Picture.** System PiP driven by the direct path. *Done when:* PiP works with play/pause and skip controls.
- **E7.7 Now Playing and media keys.** Control Centre, keyboard media keys, headphone controls. *Done when:* AirPods squeeze pauses playback.
- **E7.8 Playlist and auto-next.** Queue files; optionally continue with the next file in the folder. *Done when:* a season folder plays through.
- **E7.9 Resume and recents.** Remember position per file; recent items menu. *Done when:* reopening a file offers to resume.
- **E7.10 Chapters.** Chapter markers on the scrubber and next/previous chapter commands.
- **E7.11 Preferences.** Settings window for video, audio, subtitles, shortcuts.
- **E7.12 Display sleep.** Prevent sleep during playback only. *Done when:* the assertion is released on pause.
- **E7.13 AirPlay audio.** Route audio to AirPlay devices with sync compensation. *Done when:* lip sync holds on a HomePod.

### E8 — Formats and robustness

- **E8.1 Corpus conformance run.** Automated pass that opens every corpus file, plays 10 seconds, seeks and checks for errors. *Done when:* runs in CI with a pass-rate report.
- **E8.2 Network playback.** HTTP(S) progressive files and HLS with buffering UI and reconnect. *Done when:* playback survives a dropped connection.
- **E8.3 Variable frame rate and timestamps.** Handle VFR, timestamp gaps and discontinuities. *Done when:* screen recordings play without drift.
- **E8.4 Large and unusual files.** 8K, very high bitrate, files over 100 GB, files still being written. *Done when:* no memory growth and seeking still works.
- **E8.5 Fuzzing.** Fuzz the demux/decode entry points. *Done when:* a fuzzer runs nightly with no open crashes.
- **E8.6 Process isolation (decide).** Evaluate running demux/decode in an XPC service so a malformed file cannot take down or compromise the app. *Done when:* a go/no-go decision with a prototype.
- **E8.7 Sandboxed decoding.** Read, decode and draw subtitles in XPC services: one for files, which gets a file handle and no network, and one for streams, which gets the network and no files. *Done when:* every format plays as before, and the service can reach neither the user's files nor, for local files, the network.
- **E8.8 Surviving a crash.** *Done when:* playback goes on at the same place within a second after the service crashes, and a file that crashes it again ends with a message instead of a loop.

### E9 — Advanced processing (stretch)

- **E9.1 Spike: system frame processing.** Evaluate VideoToolbox's frame processor APIs (frame-rate conversion, super resolution) and MetalFX upscaling for quality, latency and power. *Done when:* a written comparison with sample output.
- **E9.2 Motion interpolation.** Optional motion-compensated interpolation to display refresh rate. *Done when:* 24 fps to 120 fps runs in real time at 1080p on an M-series laptop.
- **E9.3 Upscaling.** Optional high-quality or ML upscaling for low-resolution sources. *Done when:* 480p to 4K runs in real time.
- **E9.4 User shaders.** Hook points for custom Metal shaders. *Done when:* a sample sharpen shader loads from a file.
- **E9.5 Video adjustments.** Brightness, contrast, saturation, gamma, with per-file memory.

### E10 — Embeddable library (stretch)

- **E10.1 Public API.** Stable Swift and C API for `XMCCore` + `XMCRender`. *Done when:* a sample app plays video in under 50 lines.
- **E10.2 Host-provided surface.** Render into a host app's `CAMetalLayer` or texture. *Done when:* video composites inside another app's Metal scene.
- **E10.3 Documentation and versioning.** API docs and semantic versioning policy.

### E11 — Distribution

- **E11.1 Signing and notarization.** Hardened runtime, Developer ID signing, notarized DMG produced by CI.
- **E11.2 Auto-update.** Sparkle with signed appcasts and a beta channel.
- **E11.3 Crash and hang reporting.** Opt-in only, with symbolication.
- **E11.4 LGPL compliance.** Ship FFmpeg as replaceable dynamic libraries, with source offer and build scripts.
- **E11.5 Homebrew cask and website.** Download page with release notes.
- **E11.6 App Store feasibility (decide).** Sandbox impact and licence review. *Done when:* a go/no-go decision.

### E12 — Measurement

- **E12.1 Frame-timing telemetry.** Record presentation intervals and export them for analysis. *Done when:* a script turns a session into a jitter histogram.
- **E12.2 Colour reference tests.** Render known test patterns offscreen and compare with expected values in CI.
- **E12.3 Performance regression suite.** Decode and render time per frame on fixed samples, tracked over commits.
- **E12.4 Competitive scorecard.** One page comparing xmc with QuickTime, IINA and VLC on power, dropped frames, HDR correctness and startup time; refreshed each milestone.

---

## Main risks

| Risk | Impact | Mitigation |
|---|---|---|
| Owning the whole shader pipeline (D5) is more work than expected | M2/M3 slip; quality below mpv | Keep the first pass minimal (E2.3–E2.6); lean on the direct path for plain playback |
| Two presentation paths double the test surface | Bugs that appear on only one path | Shared frame type and clock; conformance run (E8.1) exercises both |
| HDR behaviour differs between built-in XDR, external HDR and SDR displays | Wrong brightness or colours for some users | Test on all three classes early in E3; compare with QuickTime as reference |
| Swift overhead or FFmpeg interop friction in hot paths (D4) | Dropped frames at high bitrates | Measure in M1 with E2.10 and E12.3; move hot loops into the C shim if needed |
| Dolby Vision handling is under-documented | E3.6 slips | Treat as stretch within M3; HDR10 base-layer fallback first |
| Malformed media as an attack surface | Security issues in a file-opening app | E8.5 fuzzing, E8.7 sandboxed decoding |

## Suggested first two weeks

1. E0.1–E0.3: project builds, FFmpeg links.
2. E1.1, E1.2, E2.1–E2.3: software-decoded video on screen through Metal.
3. E4.1, E1.5: audio out and A/V sync.
4. E2.10: stats overlay, so every later change can be measured.
