// Thin shim: FFmpeg headers plus the few things Swift cannot express directly.
#pragma once
#include <CoreVideo/CoreVideo.h>
#include <libavcodec/avcodec.h>
#include <libavfilter/avfilter.h>
#include <libavfilter/buffersink.h>
#include <libavfilter/buffersrc.h>
#include <libavformat/avformat.h>
#include <libavutil/channel_layout.h>
#include <libavutil/display.h>
#include <libavutil/dovi_meta.h>
#include <libavutil/hdr_dynamic_metadata.h>
#include <libavutil/mastering_display_metadata.h>
#include <libavutil/hwcontext.h>
#include <libavutil/opt.h>
#include <libavutil/pixdesc.h>
#include <libswresample/swresample.h>
#include <libswscale/swscale.h>

// Macros that Swift does not import.
static const int64_t XMC_NOPTS = AV_NOPTS_VALUE;
static const int XMC_EOF = AVERROR_EOF;
static const int XMC_EAGAIN = AVERROR(EAGAIN);

/// How a decoded frame is stored in a CVPixelBuffer.
typedef struct XMCPixelTarget {
    enum AVPixelFormat av_format;
    OSType cv_format;
    int bit_depth;      ///< Significant bits; 16-bit planes are MSB-aligned.
    int chroma_shift_x; ///< log2 horizontal chroma subsampling
    int chroma_shift_y;
    int is_rgb;
} XMCPixelTarget;

/// Pick the pixel buffer layout for a decoded format. Returns < 0 if unsupported.
int xmc_pixel_target(enum AVPixelFormat src, int full_range, XMCPixelTarget *out);

/// Convert/copy a decoded frame into `dst`. `ctx` is created or recreated on demand.
int xmc_copy_frame(SwsContext **ctx, const AVFrame *src, CVPixelBufferRef dst,
                   const XMCPixelTarget *target, int full_range);

/// Ask `ctx` to decode with VideoToolbox where it can. Call before avcodec_open2. FFmpeg falls
/// back to software by itself when the codec or profile has no hardware support.
int xmc_enable_hardware(AVCodecContext *ctx);
/// The pixel buffer inside a VideoToolbox frame, or NULL for a software frame.
CVPixelBufferRef xmc_hardware_buffer(const AVFrame *frame) CF_RETURNS_NOT_RETAINED;
/// Memory layout of a hardware frame's pixels.
enum AVPixelFormat xmc_hardware_format(const AVFrame *frame);

/// Clockwise rotation (0, 90, 180, 270) a stream asks for, and whether to mirror it first.
int xmc_stream_rotation(const AVStream *stream, int *mirrored);

/// Field-rate deinterlacer (bwdif). Progressive frames pass through untouched.
typedef struct XMCDeinterlacer XMCDeinterlacer;
int xmc_is_interlaced(const AVFrame *frame);
/// `first` supplies the format; it must be a software frame.
XMCDeinterlacer *xmc_deinterlacer_create(const AVFrame *first, AVRational time_base);
void xmc_deinterlacer_free(XMCDeinterlacer *d);
/// Feed a frame (NULL at the end). Output timestamps are in half ticks of `time_base`.
int xmc_deinterlacer_write(XMCDeinterlacer *d, const AVFrame *frame);
int xmc_deinterlacer_read(XMCDeinterlacer *d, AVFrame *out);
AVRational xmc_deinterlacer_time_base(const XMCDeinterlacer *d);

/// Dolby Vision colour metadata of one frame, as plain 32-bit values: the Metal shader reads the
/// same struct. Matrices are row by row. Inputs are normalised samples, 0...1.
typedef struct XMCDolbyVision {
    float nonlinear[9];  ///< Reshaped signal (minus `offset`) to PQ-coded L'M'S'
    float offset[3];
    float linear[9];     ///< Linear LMS to linear BT.2020 RGB
    int32_t pieces[3];   ///< Curve segments per component
    float pivots[3][9];
    float poly[3][8][3];
    int32_t mmr_order[3][8]; ///< 0: polynomial, 1...3: multivariate regression
    float mmr_constant[3][8];
    float mmr[3][8][3][7];
} XMCDolbyVision;

/// Returns 1 and fills `out` when the frame has usable metadata.
int xmc_dolby_vision(const AVFrame *frame, XMCDolbyVision *out);
/// Whether the picture is wrong without Dolby Vision processing (profile 5).
int xmc_needs_dolby_vision(const AVStream *stream);
/// Brightest level in nits that the metadata promises for this frame, 0 when unknown.
double xmc_peak_nits(const AVFrame *frame);

/// Resample one decoded frame (or flush, when frame is NULL) to interleaved float.
int xmc_resample(SwrContext *swr, const AVFrame *frame, float *out, int out_capacity);
/// Pitch-preserving speed change for interleaved stereo float.
typedef struct XMCTempo XMCTempo;
XMCTempo *xmc_tempo_create(int rate, int channels, double speed);
void xmc_tempo_free(XMCTempo *t);
/// Feed frames; NULL input with 0 frames marks the end.
int xmc_tempo_write(XMCTempo *t, const float *in, int frames);
/// Next block of output, valid until the following call. Returns frames, or 0 when more input is needed.
int xmc_tempo_read(XMCTempo *t, const float **out);

/// (Re)create a resampler from `frame`'s format to interleaved float at `out_rate`,
/// in FFmpeg's default layout for `channels` (2, 6 or 8).
int xmc_resampler_for_frame(SwrContext **swr, const AVFrame *frame, int out_rate, int channels);
