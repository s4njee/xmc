// Lock-free single-producer/single-consumer audio FIFO that doubles as the master clock.
// The render call is safe on the real-time audio thread: no locks, no allocation.
#pragma once
#include <stdbool.h>
#include <stdint.h>

typedef struct XMCAudioRing XMCAudioRing;

/// The most recent stretch of real audio handed to the device.
typedef struct XMCAudioAnchor {
    double media_time; ///< Media time of the first frame, seconds
    double host_time;  ///< When that frame reaches the device, seconds (CACurrentMediaTime base)
    double duration;   ///< Length of real (non-silent-fill) audio in this stretch, host seconds
    double speed;      ///< Media seconds per host second
} XMCAudioAnchor;

XMCAudioRing *_Nullable xmc_ring_create(int channels, int capacity_frames, double sample_rate);
void xmc_ring_destroy(XMCAudioRing *_Nullable r);

/// Empty the ring for playback from `media_time`, with `speed` media seconds per second of audio.
/// Producer thread only, and only while the audio device is not rendering.
void xmc_ring_reset(XMCAudioRing *_Nonnull r, double media_time, double speed);
/// Producer: copy interleaved frames in; returns how many fitted. NULL writes silence.
int xmc_ring_write(XMCAudioRing *_Nonnull r, const float *_Nullable interleaved, int frames);
/// Producer: no more data will be written.
void xmc_ring_finish(XMCAudioRing *_Nonnull r);

int xmc_ring_readable(XMCAudioRing *_Nonnull r);
/// True once the producer has finished and everything was handed to the device.
bool xmc_ring_drained(XMCAudioRing *_Nonnull r);
uint64_t xmc_ring_underrun_frames(XMCAudioRing *_Nonnull r);

/// Consumer (real-time thread): fill planar output, zero-filling any shortfall.
/// Returns the number of real frames produced. `host_ticks` is in mach_absolute_time units.
int xmc_ring_render(XMCAudioRing *_Nonnull r, float *_Nonnull const *_Nonnull out, int out_channels,
                    int frames, uint64_t host_ticks);
/// Latest anchor; false until audio has started.
bool xmc_ring_anchor(XMCAudioRing *_Nonnull r, XMCAudioAnchor *_Nonnull out);
