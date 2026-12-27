#pragma once
#include <ass/ass.h>
#include <stdint.h>

/// A library that logs nothing. libass is chatty about harmless problems in scripts.
ASS_Library *_Nullable xmc_ass_library_create(void);

/// Smallest rectangle around all images; returns 0 when there is nothing to draw.
int xmc_ass_bounds(const ASS_Image *_Nullable image, int *_Nonnull x, int *_Nonnull y, int *_Nonnull w, int *_Nonnull h);

/// Blend all images into zeroed, premultiplied BGRA memory whose top-left corner is at (x, y),
/// except those whose colour equals `skip` in the bits of `mask`.
void xmc_ass_blend(const ASS_Image *_Nullable image, uint8_t *_Nonnull bgra, int stride, int x, int y,
                   uint32_t skip, uint32_t mask);

/// Change the font of every style in a track.
void xmc_ass_set_font(ASS_Track *_Nonnull track, const char *_Nonnull name);
