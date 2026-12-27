#include "CFFmpeg.h"

int xmc_stream_rotation(const AVStream *stream, int *mirrored) {
    *mirrored = 0;
    const AVPacketSideData *side = av_packet_side_data_get(stream->codecpar->coded_side_data,
                                                           stream->codecpar->nb_coded_side_data, AV_PKT_DATA_DISPLAYMATRIX);
    if (!side || side->size < 9 * sizeof(int32_t)) return 0;
    int32_t m[9];
    memcpy(m, side->data, sizeof m);
    if ((double)m[0] * m[4] - (double)m[1] * m[3] < 0) {
        *mirrored = 1;
        av_display_matrix_flip(m, 1, 0);
    }
    double angle = av_display_rotation_get(m); // counter-clockwise, NaN when degenerate
    if (!(angle >= -360 && angle <= 360)) return 0;
    return ((int)lrint(-angle / 90) * 90 % 360 + 360) % 360;
}

struct XMCDeinterlacer {
    AVFilterGraph *graph;
    AVFilterContext *source, *sink;
};

int xmc_is_interlaced(const AVFrame *f) { return !!(f->flags & AV_FRAME_FLAG_INTERLACED); }

void xmc_deinterlacer_free(XMCDeinterlacer *d) {
    if (!d) return;
    avfilter_graph_free(&d->graph);
    av_free(d);
}

XMCDeinterlacer *xmc_deinterlacer_create(const AVFrame *f, AVRational tb) {
    XMCDeinterlacer *d = av_mallocz(sizeof *d);
    if (!d) return NULL;
    char args[256];
    snprintf(args, sizeof args, "video_size=%dx%d:pix_fmt=%d:time_base=%d/%d:pixel_aspect=1/1:colorspace=%d:range=%d",
             f->width, f->height, f->format, tb.num, tb.den, f->colorspace, f->color_range);
    AVFilterContext *deint = NULL;
    d->graph = avfilter_graph_alloc();
    if (!d->graph || avfilter_graph_create_filter(&d->source, avfilter_get_by_name("buffer"), "in", args, NULL, d->graph) < 0 ||
        // One output per field, field order from the stream, only frames marked as interlaced.
        avfilter_graph_create_filter(&deint, avfilter_get_by_name("bwdif"), "deint", "mode=send_field:parity=auto:deint=interlaced", NULL, d->graph) < 0 ||
        avfilter_graph_create_filter(&d->sink, avfilter_get_by_name("buffersink"), "out", NULL, NULL, d->graph) < 0 ||
        avfilter_link(d->source, 0, deint, 0) < 0 || avfilter_link(deint, 0, d->sink, 0) < 0 ||
        avfilter_graph_config(d->graph, NULL) < 0) {
        xmc_deinterlacer_free(d);
        return NULL;
    }
    return d;
}

int xmc_deinterlacer_write(XMCDeinterlacer *d, const AVFrame *frame) {
    return av_buffersrc_write_frame(d->source, frame);
}

int xmc_deinterlacer_read(XMCDeinterlacer *d, AVFrame *out) { return av_buffersink_get_frame(d->sink, out); }
AVRational xmc_deinterlacer_time_base(const XMCDeinterlacer *d) { return av_buffersink_get_time_base(d->sink); }

int xmc_needs_dolby_vision(const AVStream *stream) {
    const AVPacketSideData *side = av_packet_side_data_get(stream->codecpar->coded_side_data,
                                                           stream->codecpar->nb_coded_side_data, AV_PKT_DATA_DOVI_CONF);
    if (!side) return 0;
    const AVDOVIDecoderConfigurationRecord *c = (const AVDOVIDecoderConfigurationRecord *)side->data;
    return c->rpu_present_flag && c->dv_bl_signal_compatibility_id == 0 && c->dv_profile != 7;
}

int xmc_dolby_vision(const AVFrame *frame, XMCDolbyVision *out) {
    const AVFrameSideData *side = av_frame_get_side_data(frame, AV_FRAME_DATA_DOVI_METADATA);
    if (!side) return 0;
    const AVDOVIMetadata *m = (const AVDOVIMetadata *)side->data;
    const AVDOVIRpuDataHeader *h = av_dovi_get_header(m);
    const AVDOVIDataMapping *map = av_dovi_get_mapping(m);
    const AVDOVIColorMetadata *color = av_dovi_get_color(m);
    memset(out, 0, sizeof *out);
    // Hunt-Pointer-Estevez LMS (D65) to BT.2020 RGB.
    static const double to_rgb[9] = {3.064397, -2.165961, 0.101557, -0.656130, 1.785569, -0.129440, 0.017361, -0.047245, 1.029890};
    for (int i = 0; i < 9; i++) {
        out->nonlinear[i] = av_q2d(color->ycc_to_rgb_matrix[i]);
        double sum = 0;
        for (int k = 0; k < 3; k++) sum += to_rgb[i / 3 * 3 + k] * av_q2d(color->rgb_to_lms_matrix[k * 3 + i % 3]);
        out->linear[i] = sum;
    }
    const double one = (double)(1LL << h->coef_log2_denom), top = (double)((1 << h->bl_bit_depth) - 1);
    for (int c = 0; c < 3; c++) {
        out->offset[c] = av_q2d(color->ycc_to_rgb_offset[c]);
        const AVDOVIReshapingCurve *curve = &map->curves[c];
        if (curve->num_pivots < 2 || curve->num_pivots > AV_DOVI_MAX_PIECES + 1) return 0;
        out->pieces[c] = curve->num_pivots - 1;
        for (int i = 0; i < curve->num_pivots; i++) out->pivots[c][i] = curve->pivots[i] / top;
        for (int i = 0; i < out->pieces[c]; i++) {
            if (curve->mapping_idc[i] == AV_DOVI_MAPPING_POLYNOMIAL) {
                for (int k = 0; k <= curve->poly_order[i] && k < 3; k++) out->poly[c][i][k] = curve->poly_coef[i][k] / one;
            } else {
                out->mmr_order[c][i] = av_clip(curve->mmr_order[i], 1, 3);
                out->mmr_constant[c][i] = curve->mmr_constant[i] / one;
                for (int o = 0; o < out->mmr_order[c][i]; o++)
                    for (int k = 0; k < 7; k++) out->mmr[c][i][o][k] = curve->mmr_coef[i][o][k] / one;
            }
        }
    }
    return 1;
}

static double pq_nits(double e) {
    double p = pow(e, 1 / 78.84375), n = fmax(p - 0.8359375, 0) / (18.8515625 - 18.6875 * p);
    return 10000 * pow(n, 1 / 0.1593017578125);
}

double xmc_peak_nits(const AVFrame *frame) {
    const AVFrameSideData *side;
    // Per-scene values first, then those for the whole film.
    if ((side = av_frame_get_side_data(frame, AV_FRAME_DATA_DOVI_METADATA))) {
        const AVDOVIDmData *l1 = av_dovi_find_level((const AVDOVIMetadata *)side->data, 1);
        if (l1 && l1->l1.max_pq > 0) return pq_nits(l1->l1.max_pq / 4095.0);
    }
    if ((side = av_frame_get_side_data(frame, AV_FRAME_DATA_DYNAMIC_HDR_PLUS))) {
        const AVDynamicHDRPlus *plus = (const AVDynamicHDRPlus *)side->data;
        double most = 0;
        if (plus->num_windows > 0)
            for (int i = 0; i < 3; i++) most = fmax(most, av_q2d(plus->params[0].maxscl[i]) * 10000);
        if (most > 0) return most;
    }
    double mastering = 0;
    if ((side = av_frame_get_side_data(frame, AV_FRAME_DATA_MASTERING_DISPLAY_METADATA))) {
        const AVMasteringDisplayMetadata *d = (const AVMasteringDisplayMetadata *)side->data;
        if (d->has_luminance) mastering = av_q2d(d->max_luminance);
    }
    if ((side = av_frame_get_side_data(frame, AV_FRAME_DATA_CONTENT_LIGHT_LEVEL))) {
        const AVContentLightMetadata *l = (const AVContentLightMetadata *)side->data;
        if (l->MaxCLL > 0) return l->MaxCLL;
    }
    return mastering;
}
