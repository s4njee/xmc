#include "CFFmpeg.h"

int xmc_pixel_target(enum AVPixelFormat src, int full, XMCPixelTarget *out) {
    const AVPixFmtDescriptor *d = av_pix_fmt_desc_get(src);
    if (!d || (d->flags & AV_PIX_FMT_FLAG_HWACCEL) || !sws_isSupportedInput(src))
        return AVERROR(ENOSYS);

    if (d->flags & (AV_PIX_FMT_FLAG_RGB | AV_PIX_FMT_FLAG_PAL)) {
        *out = (XMCPixelTarget){AV_PIX_FMT_BGRA, kCVPixelFormatType_32BGRA, 8, 0, 0, 1};
        return 0;
    }

    int gray = d->nb_components < 3;
    int sx = gray ? 1 : d->log2_chroma_w > 0;
    int sy = gray ? 1 : d->log2_chroma_h > 0;
    if (!sx && sy) sy = 0; // 4:4:0 has no biplanar layout: upsample to 4:4:4
    int depth = d->comp[0].depth;
    int layout = sx ? (sy ? 0 : 1) : 2; // 4:2:0, 4:2:2, 4:4:4

    static const enum AVPixelFormat av8[] = {AV_PIX_FMT_NV12, AV_PIX_FMT_NV16, AV_PIX_FMT_NV24};
    static const enum AVPixelFormat av10[] = {AV_PIX_FMT_P010LE, AV_PIX_FMT_P210LE, AV_PIX_FMT_P410LE};
    static const enum AVPixelFormat av16[] = {AV_PIX_FMT_P016LE, AV_PIX_FMT_P216LE, AV_PIX_FMT_P416LE};
    static const OSType cv8[2][3] = {
        {kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange,
         kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange},
        {kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_422YpCbCr8BiPlanarFullRange,
         kCVPixelFormatType_444YpCbCr8BiPlanarFullRange}};
    static const OSType cv10[2][3] = {
        {kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
         kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange},
        {kCVPixelFormatType_420YpCbCr10BiPlanarFullRange, kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
         kCVPixelFormatType_444YpCbCr10BiPlanarFullRange}};

    out->av_format = depth <= 8 ? av8[layout] : depth <= 10 ? av10[layout] : av16[layout];
    // The 10-bit CoreVideo layouts are 16-bit MSB-aligned planes, so they also carry 12/16-bit data.
    out->cv_format = depth <= 8 ? cv8[!!full][layout] : cv10[!!full][layout];
    out->bit_depth = depth < 8 ? 8 : depth;
    out->chroma_shift_x = sx;
    out->chroma_shift_y = sy;
    out->is_rgb = 0;
    return sws_isSupportedOutput(out->av_format) ? 0 : AVERROR(ENOSYS);
}

int xmc_enable_hardware(AVCodecContext *ctx) {
    // With a device set, FFmpeg's default get_format picks VideoToolbox when it is offered.
    return av_hwdevice_ctx_create(&ctx->hw_device_ctx, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, NULL, NULL, 0);
}

CVPixelBufferRef xmc_hardware_buffer(const AVFrame *f) {
    return f->format == AV_PIX_FMT_VIDEOTOOLBOX ? (CVPixelBufferRef)f->data[3] : NULL;
}

enum AVPixelFormat xmc_hardware_format(const AVFrame *f) {
    return f->hw_frames_ctx ? ((AVHWFramesContext *)f->hw_frames_ctx->data)->sw_format : AV_PIX_FMT_NONE;
}

static void no_free(void *opaque, uint8_t *data) {}

int xmc_copy_frame(SwsContext **pctx, const AVFrame *src, CVPixelBufferRef dst,
                   const XMCPixelTarget *target, int full) {
    SwsContext *c = *pctx;
    if (!c || c->src_w != src->width || c->src_h != src->height || c->src_format != src->format ||
        c->dst_format != target->av_format || c->src_range != full) {
        sws_freeContext(c);
        *pctx = c = sws_alloc_context();
        if (!c) return AVERROR(ENOMEM);
        c->src_w = c->dst_w = src->width;
        c->src_h = c->dst_h = src->height;
        c->src_format = src->format;
        c->dst_format = target->av_format;
        c->src_range = full;
        c->dst_range = target->is_rgb ? 1 : full; // never rescale YUV range here: the shader does it
        c->flags = SWS_BILINEAR | SWS_ACCURATE_RND;
        c->threads = 4;
        int ret = sws_init_context(c, NULL, NULL);
        if (ret < 0) {
            sws_freeContext(c);
            *pctx = NULL;
            return ret;
        }
    }

    if (CVPixelBufferLockBaseAddress(dst, 0) != kCVReturnSuccess) return AVERROR_EXTERNAL;
    int ret = AVERROR(ENOMEM);
    AVFrame *out = av_frame_alloc();
    if (out) {
        out->width = src->width;
        out->height = src->height;
        out->format = target->av_format;
        if (CVPixelBufferIsPlanar(dst)) {
            for (int i = 0; i < 2; i++) {
                out->data[i] = CVPixelBufferGetBaseAddressOfPlane(dst, i);
                out->linesize[i] = (int)CVPixelBufferGetBytesPerRowOfPlane(dst, i);
            }
        } else {
            out->data[0] = CVPixelBufferGetBaseAddress(dst);
            out->linesize[0] = (int)CVPixelBufferGetBytesPerRow(dst);
        }
        // swscale wants a refcounted destination; the pixel buffer owns the memory.
        out->buf[0] = av_buffer_create(out->data[0], CVPixelBufferGetDataSize(dst), no_free, NULL, 0);
        if (out->buf[0]) ret = sws_scale_frame(c, out, src);
        av_frame_free(&out);
    }
    CVPixelBufferUnlockBaseAddress(dst, 0);
    return ret < 0 ? ret : 0;
}

int xmc_resampler_for_frame(SwrContext **swr, const AVFrame *frame, int out_rate, int channels) {
    swr_free(swr);
    AVChannelLayout in = {0}, out = {0};
    int ret;
    // Files without a channel layout still need one for the downmix matrix.
    if (frame->ch_layout.order == AV_CHANNEL_ORDER_UNSPEC)
        av_channel_layout_default(&in, frame->ch_layout.nb_channels);
    else if ((ret = av_channel_layout_copy(&in, &frame->ch_layout)) < 0)
        return ret;
    av_channel_layout_default(&out, channels);
    ret = swr_alloc_set_opts2(swr, &out, AV_SAMPLE_FMT_FLT, out_rate, &in, frame->format,
                              frame->sample_rate, 0, NULL);
    av_channel_layout_uninit(&in);
    if (ret >= 0) ret = swr_init(*swr);
    if (ret < 0) swr_free(swr);
    return ret;
}

int xmc_resample(SwrContext *swr, const AVFrame *frame, float *out, int cap) {
    uint8_t *planes[1] = {(uint8_t *)out};
    return swr_convert(swr, planes, cap, frame ? (const uint8_t *const *)frame->extended_data : NULL,
                       frame ? frame->nb_samples : 0);
}
