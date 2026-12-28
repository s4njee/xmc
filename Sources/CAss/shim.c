#include "CAss.h"
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>

static void quiet(int level, const char *fmt, va_list args, void *data) {
    (void)level; (void)fmt; (void)args; (void)data;
}

ASS_Library *xmc_ass_library_create(void) {
    ASS_Library *library = ass_library_init();
    if (library) ass_set_message_cb(library, quiet, NULL);
    return library;
}

int xmc_ass_bounds(const ASS_Image *i, int *x, int *y, int *w, int *h) {
    int x0 = 1 << 30, y0 = 1 << 30, x1 = -(1 << 30), y1 = -(1 << 30);
    for (; i; i = i->next) {
        if (i->w <= 0 || i->h <= 0) continue;
        if (i->dst_x < x0) x0 = i->dst_x;
        if (i->dst_y < y0) y0 = i->dst_y;
        if (i->dst_x + i->w > x1) x1 = i->dst_x + i->w;
        if (i->dst_y + i->h > y1) y1 = i->dst_y + i->h;
    }
    *x = x0; *y = y0; *w = x1 - x0; *h = y1 - y0;
    return x1 > x0 && y1 > y0;
}

static inline uint32_t div255(uint32_t v) { return (v + 128 + ((v + 128) >> 8)) >> 8; }

void xmc_ass_blend(const ASS_Image *i, uint8_t *bgra, int stride, int x, int y,
                   uint32_t skip, uint32_t mask) {
    for (; i; i = i->next) {
        const uint32_t r = i->color >> 24, g = i->color >> 16 & 255, b = i->color >> 8 & 255, opacity = 255 - (i->color & 255);
        if (!opacity || (mask && (i->color & mask) == skip)) continue;
        for (int row = 0; row < i->h; row++) {
            const uint8_t *src = i->bitmap + (ptrdiff_t)row * i->stride;
            uint8_t *dst = bgra + (ptrdiff_t)(i->dst_y - y + row) * stride + (ptrdiff_t)(i->dst_x - x) * 4;
            for (int col = 0; col < i->w; col++, dst += 4) {
                if (!src[col]) continue;
                const uint32_t a = div255(src[col] * opacity), rest = 255 - a;
                dst[0] = div255(b * a + dst[0] * rest);
                dst[1] = div255(g * a + dst[1] * rest);
                dst[2] = div255(r * a + dst[2] * rest);
                dst[3] = a + div255(dst[3] * rest);
            }
        }
    }
}

void xmc_ass_set_font(ASS_Track *track, const char *name) {
    for (int i = 0; i < track->n_styles; i++) {
        free(track->styles[i].FontName);
        track->styles[i].FontName = strdup(name);
    }
}
