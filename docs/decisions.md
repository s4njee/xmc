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
them in C. The work is moving `MediaFile`, the decoders and `PacketBuffer` behind the service.
Until then a malicious file runs with the user's full permissions. Fuzzing found no crash in
about 18,000 damaged files, which lowers the risk but does not remove it.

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
