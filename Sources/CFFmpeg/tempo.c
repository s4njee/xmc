#include "CFFmpeg.h"

struct XMCTempo {
    AVFilterGraph *graph;
    AVFilterContext *source, *sink;
    AVFrame *out;
    int rate, channels;
    int64_t pts;
};

void xmc_tempo_free(XMCTempo *t) {
    if (!t) return;
    avfilter_graph_free(&t->graph);
    av_frame_free(&t->out);
    av_free(t);
}

XMCTempo *xmc_tempo_create(int rate, int channels, double speed) {
    XMCTempo *t = av_mallocz(sizeof *t);
    if (!t) return NULL;
    t->rate = rate;
    t->channels = channels;
    t->graph = avfilter_graph_alloc();
    t->out = av_frame_alloc();
    char args[160];
    const char *layout = channels == 8 ? "7.1" : channels == 6 ? "5.1" : "stereo";
    snprintf(args, sizeof args, "sample_rate=%d:sample_fmt=flt:channel_layout=%s:time_base=1/%d", rate, layout, rate);
    AVFilterContext *last = NULL, *next = NULL;
    if (!t->graph || !t->out ||
        avfilter_graph_create_filter(&t->source, avfilter_get_by_name("abuffer"), "in", args, NULL, t->graph) < 0)
        goto fail;
    last = t->source;
    // One atempo cannot go below 0.5, and blends less audibly in steps of at most 2.
    while (speed < 0.999 || speed > 1.001) {
        double step = speed < 0.5 ? 0.5 : speed > 2 ? 2 : speed;
        snprintf(args, sizeof args, "%f", step);
        if (avfilter_graph_create_filter(&next, avfilter_get_by_name("atempo"), NULL, args, NULL, t->graph) < 0 ||
            avfilter_link(last, 0, next, 0) < 0)
            goto fail;
        last = next;
        speed /= step;
    }
    if (avfilter_graph_create_filter(&t->sink, avfilter_get_by_name("abuffersink"), "out", NULL, NULL, t->graph) < 0 ||
        avfilter_link(last, 0, t->sink, 0) < 0 || avfilter_graph_config(t->graph, NULL) < 0)
        goto fail;
    return t;
fail:
    xmc_tempo_free(t);
    return NULL;
}

int xmc_tempo_write(XMCTempo *t, const float *in, int frames) {
    if (!in) return av_buffersrc_add_frame(t->source, NULL);
    AVFrame *f = av_frame_alloc();
    if (!f) return AVERROR(ENOMEM);
    f->format = AV_SAMPLE_FMT_FLT;
    f->sample_rate = t->rate;
    f->nb_samples = frames;
    f->pts = t->pts;
    av_channel_layout_default(&f->ch_layout, t->channels);
    int ret = av_frame_get_buffer(f, 0);
    if (ret >= 0) {
        memcpy(f->data[0], in, (size_t)frames * t->channels * sizeof(float));
        ret = av_buffersrc_add_frame(t->source, f);
        t->pts += frames;
    }
    av_frame_free(&f);
    return ret;
}

int xmc_tempo_read(XMCTempo *t, const float **out) {
    av_frame_unref(t->out);
    if (av_buffersink_get_frame(t->sink, t->out) < 0) return 0;
    *out = (const float *)t->out->data[0];
    return t->out->nb_samples;
}
