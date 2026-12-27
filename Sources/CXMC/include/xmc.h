/* C interface to the xmc player. Link libXMCEmbed.
 *
 * Every function may be called from any thread, except xmc_render, which must stay on one.
 * Versions follow semantic versioning: see docs/api.md. */
#ifndef XMC_H
#define XMC_H

#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

#define XMC_API_VERSION 1

typedef struct xmc_player xmc_player;

typedef enum xmc_state {
    XMC_IDLE, XMC_OPENING, XMC_PLAYING, XMC_PAUSED, XMC_SEEKING, XMC_BUFFERING, XMC_ENDED, XMC_FAILED
} xmc_state;

/* The version of the library that is loaded, to compare with XMC_API_VERSION. */
int xmc_api_version(void);

/* Opens a path or an http(s) address and begins to play. `device` is the id<MTLDevice> to draw
 * with, or NULL for the default one. Returns NULL only when there is no usable GPU. Problems
 * with the file show up as XMC_FAILED. */
xmc_player *xmc_create(const char *path_or_url, void *device);
void xmc_destroy(xmc_player *player);

void xmc_set_playing(xmc_player *player, bool playing);
void xmc_seek(xmc_player *player, double seconds);
void xmc_set_volume(xmc_player *player, float volume);
void xmc_set_speed(xmc_player *player, double speed);

xmc_state xmc_get_state(xmc_player *player);
double xmc_get_time(xmc_player *player);
/* 0 until the file is open, and for live streams. */
double xmc_get_duration(xmc_player *player);
/* As displayed. Returns false when there is no video, or not yet. */
bool xmc_get_size(xmc_player *player, double *width, double *height);

/* Encodes the picture due at `host_time` (seconds, as from CACurrentMediaTime) into `texture`,
 * letterboxed to fit, including subtitles. `texture` is an id<MTLTexture> usable as a render
 * target, in MTLPixelFormatBGR10A2Unorm (values as encoded in the video) or
 * MTLPixelFormatRGBA16Float (HDR as linear BT.2020 with SDR white at 1). `command_buffer` is an
 * id<MTLCommandBuffer> of your own: commit it yourself. Returns false if nothing was encoded. */
bool xmc_render(xmc_player *player, void *command_buffer, void *texture, double host_time);

#ifdef __cplusplus
}
#endif
#endif
