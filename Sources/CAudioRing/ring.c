#include "CAudioRing.h"
#include <mach/mach_time.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

struct XMCAudioRing {
    int channels, capacity;
    double rate, seconds_per_tick;
    float *data;
    _Atomic uint64_t written, read, underrun;
    _Atomic double base, speed;
    _Atomic bool finished;
    // Seqlock-protected anchor: written by the audio thread, read from anywhere.
    _Atomic uint32_t seq;
    _Atomic double a_media, a_host, a_duration;
};

XMCAudioRing *xmc_ring_create(int channels, int capacity, double rate) {
    if (channels < 1 || capacity < 1 || rate <= 0) return NULL;
    XMCAudioRing *r = calloc(1, sizeof *r);
    if (!r) return NULL;
    r->data = calloc((size_t)capacity * channels, sizeof(float));
    if (!r->data) { free(r); return NULL; }
    r->channels = channels;
    r->capacity = capacity;
    r->rate = rate;
    atomic_store(&r->speed, 1.0);
    atomic_store(&r->a_duration, -1.0);
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    r->seconds_per_tick = (double)tb.numer / tb.denom * 1e-9;
    return r;
}

void xmc_ring_destroy(XMCAudioRing *r) {
    if (!r) return;
    free(r->data);
    free(r);
}

void xmc_ring_reset(XMCAudioRing *r, double media_time, double speed) {
    atomic_store(&r->finished, false);
    // `read` goes first, so that a concurrent xmc_ring_readable never sees read > written.
    atomic_store(&r->read, 0);
    atomic_store(&r->written, 0);
    atomic_store(&r->base, media_time);
    atomic_store(&r->speed, speed);
    atomic_fetch_add(&r->seq, 1);
    atomic_store(&r->a_duration, -1.0); // no audio has reached the device yet
    atomic_fetch_add(&r->seq, 1);
}
void xmc_ring_finish(XMCAudioRing *r) { atomic_store(&r->finished, true); }

int xmc_ring_readable(XMCAudioRing *r) {
    uint64_t rd = atomic_load(&r->read); // read first, so the difference cannot go negative
    return (int)(atomic_load(&r->written) - rd);
}

bool xmc_ring_drained(XMCAudioRing *r) {
    return atomic_load(&r->finished) && xmc_ring_readable(r) == 0;
}

uint64_t xmc_ring_underrun_frames(XMCAudioRing *r) { return atomic_load(&r->underrun); }

int xmc_ring_write(XMCAudioRing *r, const float *in, int frames) {
    uint64_t w = atomic_load_explicit(&r->written, memory_order_relaxed);
    uint64_t rd = atomic_load_explicit(&r->read, memory_order_acquire);
    int space = r->capacity - (int)(w - rd);
    int n = frames < space ? frames : space;
    for (int done = 0; done < n;) {
        int at = (int)((w + done) % r->capacity);
        int run = r->capacity - at < n - done ? r->capacity - at : n - done;
        size_t bytes = (size_t)run * r->channels * sizeof(float);
        float *dst = r->data + (size_t)at * r->channels;
        if (in) memcpy(dst, in + (size_t)done * r->channels, bytes);
        else memset(dst, 0, bytes);
        done += run;
    }
    atomic_store_explicit(&r->written, w + (n > 0 ? n : 0), memory_order_release);
    return n > 0 ? n : 0;
}

int xmc_ring_render(XMCAudioRing *r, float *const *out, int out_channels, int frames, uint64_t ticks) {
    uint64_t rd = atomic_load_explicit(&r->read, memory_order_relaxed);
    uint64_t w = atomic_load_explicit(&r->written, memory_order_acquire);
    int avail = (int)(w - rd);
    int n = frames < avail ? frames : avail;

    for (int c = 0; c < out_channels; c++) {
        int src = c < r->channels ? c : r->channels - 1;
        for (int i = 0; i < n; i++)
            out[c][i] = r->data[((rd + i) % r->capacity) * r->channels + src];
        if (n < frames) memset(out[c] + n, 0, (size_t)(frames - n) * sizeof(float));
    }

    if (n > 0) {
        uint32_t s = atomic_load_explicit(&r->seq, memory_order_relaxed);
        atomic_store(&r->seq, s + 1);
        atomic_store(&r->a_media, atomic_load(&r->base) + (double)rd / r->rate * atomic_load(&r->speed));
        atomic_store(&r->a_host, (double)ticks * r->seconds_per_tick);
        atomic_store(&r->a_duration, n / r->rate);
        atomic_store(&r->seq, s + 2);
    }
    if (n < frames && !atomic_load(&r->finished))
        atomic_fetch_add(&r->underrun, (uint64_t)(frames - n));
    atomic_store_explicit(&r->read, rd + n, memory_order_release);
    return n;
}

bool xmc_ring_anchor(XMCAudioRing *r, XMCAudioAnchor *out) {
    for (;;) {
        uint32_t a = atomic_load(&r->seq);
        if (a & 1) continue;
        out->media_time = atomic_load(&r->a_media);
        out->host_time = atomic_load(&r->a_host);
        out->duration = atomic_load(&r->a_duration);
        out->speed = atomic_load(&r->speed);
        if (atomic_load(&r->seq) == a) return out->duration >= 0;
    }
}
