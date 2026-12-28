# Decisions

Results of the evaluations in [plan.md](../plan.md). Measured on an M1 Max with macOS 26 on
2026-12-27. The Mac was very busy with other work, so treat times as upper bounds.

## E1.6 — `AVSampleBufferRenderSynchronizer` as the clock: no

`prototypes/synchronizer` plays silence through it.

| | Synchronizer | xmc's own clock |
|---|---|---|
| First start | 90 ms | not measured the same way |
| Restart after a seek | 79–81 ms, every time | depends on decoding; the clock itself starts with the first audio buffer |
| Steadiness against the host clock, 7 s | within 0.25 ms | about 1 ms median A/V error on screen |
| Pitch-corrected speed, per-sample gap filling | the system's | ours |

It is a very steady clock. But it adds about 80 ms to every seek, and hides the audio samples we
fill gaps with. We keep the audio ring as master, and drive `AVSampleBufferDisplayLayer` with a
timebase that follows it, which stays within 1 ms.
**Look again** if AirPlay 2 matters more than seek speed: `AVSampleBufferAudioRenderer` buffers
ahead for AirPlay, `AVAudioEngine` does not.

## E8.6 — Decoding in a separate process: go, before a 1.0 release

`prototypes/isolation` passes 4K 10-bit pictures as IOSurfaces from a sandboxed XPC service.

| | Measured |
|---|---|
| Starting the service and opening a file | 204 ms, once per launch |
| Round trip for one 4K frame, without copying | 0.09 ms median, 0.26 ms p99 |
| Service crashes on purpose | the app keeps running; the service answers again after 36 ms |
| The service tries to read another file | refused; it only sees the file handle it was given |

The cost is small and the protection real: media files come from strangers, and FFmpeg parses
them in C. Fuzzing found no crash in about 18,000 damaged files, which lowers the risk but does
not remove it.

**Built since.** `MediaPipeline` is everything that touches a file's bytes: `LocalPipeline` runs it
in the same process, `RemotePipeline` in a service. The app uses the service; the Swift package
and the C interface decode in their host's process unless told otherwise.

- There are two kinds of service with the same program. The one for files has no network. The one
  for streams has the network, and no access to files.
- Every film gets a new process, which ends when the film closes, so a file that has taken one
  over cannot watch the next. macOS starts a service again only 10 seconds after its last start.
  The app therefore contains four copies for files and two for streams, 1.4 MB each, and takes them
  in turns. Only the fifth film within 10 seconds has to wait.
- A service that hangs ends itself 1.5 s after its film closes. If it is completely frozen, the app
  ends it after 2 s.
- The app opens a file and passes on a read-only handle. Pictures come back as IOSurfaces, without
  copying. The app checks sizes, formats and numbers before it uses anything from a service.
- The first picture appears as fast as before, in about 0.6 s from launch. For that, the app keeps
  one request open: otherwise macOS runs a service at background priority, and it took 3 to 6 s.
- After a crash a new service continues at the same place; macOS starts it in about 0.3 s. A second
  crash within 10 seconds is reported as an error. Killing a service with `SIGKILL` is
  different: macOS then waits until 10 seconds after its last start.
- **What it does not do:** a service taken over by a file can still show wrong pictures and play
  wrong sound, and read the file that is open. The one for streams can also use the network, the
  local one included.
- **What no longer works:** a playlist (`.m3u8`) saved on the Mac, because it points to other files.
  Its address on the web works.

## E9.1 — Apple's frame processors: not now

`prototypes/frameprocessor`, on a film clip in 1080p. Quality is measured against the real
frames that were left out, or against the original before shrinking.

| In-between frames | Time each | PSNR |
|---|---|---|
| Blending two frames | – | 27.1 dB |
| `VTFrameRateConversion` | 52 ms | 39.9 dB |
| The same, four at once (24 to 120 fps) | 57 ms for all; the budget is 41.7 ms | – |
| `VTLowLatencyFrameInterpolation`, 720p | 11.5 ms | 38.1 dB |
| The same at 1080p | does not start | – |

| Enlarging 540p to 1080p | Time | PSNR |
|---|---|---|
| Lanczos (what xmc does) | under 1 ms | **47.6 dB** |
| MetalFX spatial | 0.8 ms | 44.9 dB |
| `VTLowLatencySuperResolutionScaler` | 4.8 ms | 43.3 dB |

- **Interpolation (E9.2)** looks good but misses real time for 24 to 120 fps in 1080p. Measure again
  on an idle Mac and on newer chips before building it. It needs macOS 15.4 or later.
- **Upscaling (E9.3)**: both alternatives are further from the original than Lanczos. PSNR rewards
  faithfulness, not apparent sharpness, so a viewing test could still disagree. Not worth a second
  scaling path now.

## E11.6 — Mac App Store: no

- The sandbox blocks two features: loading `movie.en.srt` next to `movie.mkv`, and continuing with
  the next file in a folder. Both need access to files the user did not pick.
- App Store terms and the LGPL's right to replace libraries do not fit together well. That needs a
  lawyer, and other LGPL players have avoided the question.
- A notarized download has neither problem.
