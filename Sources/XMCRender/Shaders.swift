/// Compiled when the renderer starts, because command-line SwiftPM builds do not reliably
/// compile .metal files. E5.6 can move this to a precompiled library.
let shaderSource = """
#include <metal_stdlib>
using namespace metal;

// One triangle that covers the viewport.
vertex float4 cover_vertex(uint id [[vertex_id]]) {
    float2 uv = float2((id << 1) & 2, id & 2);
    return float4(uv * float2(2, -2) + float2(-1, 1), 0, 1);
}

struct Pass {
    int taps;       // texels per pixel
    float antiring; // how strongly overshoot is limited to the range of the nearest texels
};

// Weighted sum of `taps` texels along one axis. The table holds, for each output pixel, the
// index of its first texel followed by the weights.
static float4 filter_line(texture2d<float> source, bool vertical, int index, int cross,
                          constant Pass &pass, const device float *table) {
    const device float *entry = table + index * (pass.taps + 1);
    int first = int(entry[0]);
    int limit = int(vertical ? source.get_height() : source.get_width()) - 1;
    float4 sum = 0, low = 1, high = 0;
    for (int i = 0; i < pass.taps; i++) {
        int at = clamp(first + i, 0, limit);
        float4 texel = source.read(vertical ? uint2(cross, at) : uint2(at, cross));
        sum += texel * entry[1 + i];
        if (pass.antiring > 0 && (i == pass.taps / 2 - 1 || i == pass.taps / 2)) {
            low = min(low, texel);
            high = max(high, texel);
        }
    }
    return pass.antiring > 0 ? mix(sum, clamp(sum, low, high), pass.antiring) : sum;
}

fragment float4 horizontal_fragment(float4 position [[position]],
                                    constant Pass &pass [[buffer(0)]],
                                    const device float *table [[buffer(1)]],
                                    texture2d<float> source [[texture(0)]]) {
    return filter_line(source, false, int(position.x), int(position.y), pass, table);
}

struct Uniforms {
    float3x3 toRGB;
    float3 offset;
    int4 rotation;   // 2x2 matrix from view pixels to picture pixels
    int2 origin;     // view position of the picture
    int2 shift;      // added after the rotation
    uint isRGB;
    float dither;    // size of one output step
    uint transfer;   // 0 SDR, 1 PQ, 2 HLG
    uint linear;     // 1: tone map to linear BT.2020 with SDR white at 1.0; 0: leave encoded
    float sourcePeak; // nits
    float targetPeak; // nits
    float sampleScale; // texture value to 0...1 of the full code range
    uint dolbyVision;
    float4 adjust;   // brightness, contrast, saturation, gamma
    uint adjusts;
};

constant float sdrWhite = 203; // nits, ITU-R BT.2408

static float3 pq_to_nits(float3 e) {
    float3 p = pow(saturate(e), 1 / 78.84375);
    return 10000 * pow(max(p - 0.8359375, 0) / (18.8515625 - 18.6875 * p), 1 / 0.1593017578125);
}
static float3 nits_to_pq(float3 n) {
    float3 p = pow(saturate(n / 10000), 0.1593017578125);
    return pow((0.8359375 + 18.8515625 * p) / (1 + 18.6875 * p), 78.84375);
}

// HLG to the light of a 1000 nit display.
static float3 hlg_to_nits(float3 e) {
    float3 scene = select((exp((e - 0.55991073) / 0.17883277) + 0.28466892) / 12, e * e / 3, e <= 0.5);
    float y = dot(scene, float3(0.2627, 0.6780, 0.0593));
    return 1000 * pow(max(y, 1e-6), 0.2) * scene;
}

// ITU-R BT.2390 roll-off: untouched up to a knee, then a smooth curve that ends exactly at the
// display's peak. Applied to the brightest channel, which keeps hues.
static float3 tone_map(float3 nits, float sourcePeak, float targetPeak) {
    float brightest = max3(nits.r, nits.g, nits.b);
    if (sourcePeak <= targetPeak || brightest <= 0) return min(nits, targetPeak);
    float top = nits_to_pq(sourcePeak).x;
    float e = min(nits_to_pq(brightest).x / top, 1.0), limit = nits_to_pq(targetPeak).x / top, knee = 1.5 * limit - 0.5;
    if (e > knee) {
        float t = (e - knee) / (1 - knee), t2 = t * t, t3 = t2 * t;
        e = (2 * t3 - 3 * t2 + 1) * knee + (t3 - 2 * t2 + t) * (1 - knee) + (-2 * t3 + 3 * t2) * limit;
    }
    return nits * (pq_to_nits(e * top).x / brightest);
}

// Same layout as XMCDolbyVision in CFFmpeg.h.
struct DolbyVision {
    float nonlinear[9];
    float offset[3];
    float linear[9];
    int pieces[3];
    float pivots[3][9];
    float poly[3][8][3];
    int mmr_order[3][8];
    float mmr_constant[3][8];
    float mmr[3][8][3][7];
};

static float reshape(const device DolbyVision &d, int c, float3 s) {
    float x = clamp(s[c], d.pivots[c][0], d.pivots[c][d.pieces[c]]);
    int i = 0;
    while (i < d.pieces[c] - 1 && x >= d.pivots[c][i + 1]) i++;
    if (d.mmr_order[c][i] == 0) return saturate(d.poly[c][i][0] + x * (d.poly[c][i][1] + x * d.poly[c][i][2]));
    float terms[7] = { s.x, s.y, s.z, s.x * s.y, s.x * s.z, s.y * s.z, s.x * s.y * s.z };
    float sum = d.mmr_constant[c][i];
    for (int k = 0; k < 7; k++) {
        float power = terms[k];
        for (int o = 0; o < d.mmr_order[c][i]; o++) { sum += d.mmr[c][i][o][k] * power; power *= terms[k]; }
    }
    return saturate(sum);
}

static float3 rows(const device float *m, float3 v) {
    return float3(dot(float3(m[0], m[1], m[2]), v), dot(float3(m[3], m[4], m[5]), v), dot(float3(m[6], m[7], m[8]), v));
}

static float3 dolby_vision_to_nits(const device DolbyVision &d, float3 s) {
    float3 shaped = float3(reshape(d, 0, s), reshape(d, 1, s), reshape(d, 2, s));
    float3 lms = pq_to_nits(rows(d.nonlinear, shaped - float3(d.offset[0], d.offset[1], d.offset[2])));
    return max(rows(d.linear, lms), 0);
}

// On the encoded signal, where equal steps look equal.
static float3 adjusted(float3 rgb, float4 a) {
    rgb = (pow(saturate(rgb), 1 / a.w) - 0.5) * a.y + 0.5 + a.x;
    return saturate(mix(float3(dot(rgb, float3(0.2126, 0.7152, 0.0722))), rgb, a.z));
}

// Interleaved gradient noise: even, without a visible pattern.
static float noise(float2 p) {
    return fract(52.9829189 * fract(dot(p, float2(0.06711056, 0.00583715)))) - 0.5;
}

fragment float4 final_fragment(float4 position [[position]],
                               constant Pass &lumaPass [[buffer(0)]],
                               const device float *lumaTable [[buffer(1)]],
                               constant Pass &chromaPass [[buffer(2)]],
                               const device float *chromaTable [[buffer(3)]],
                               constant Uniforms &u [[buffer(4)]],
                               const device DolbyVision &vision [[buffer(5)]],
                               texture2d<float> luma [[texture(0)]],
                               texture2d<float> chroma [[texture(1)]]) {
    int2 view = int2(position.xy) - u.origin;
    int2 at = int2(u.rotation.x * view.x + u.rotation.y * view.y, u.rotation.z * view.x + u.rotation.w * view.y) + u.shift;
    float4 y = filter_line(luma, true, at.y, at.x, lumaPass, lumaTable);
    float3 rgb = y.rgb;
    float3 nits = 0;
    if (!u.isRGB) {
        float4 c = filter_line(chroma, true, at.y, at.x, chromaPass, chromaTable);
        float3 yuv = float3(y.r, c.rg);
        rgb = u.toRGB * yuv + u.offset;
        if (u.dolbyVision) {
            nits = dolby_vision_to_nits(vision, yuv * u.sampleScale);
            rgb = nits_to_pq(nits);
        }
    }
    if (u.linear) {
        if (!u.dolbyVision) nits = u.transfer == 1 ? pq_to_nits(rgb) : hlg_to_nits(saturate(rgb));
        if (u.adjusts) nits = pq_to_nits(adjusted(nits_to_pq(nits), u.adjust));
        return float4(tone_map(nits, u.sourcePeak, u.targetPeak) / sdrWhite, 1);
    }
    if (u.adjusts) rgb = adjusted(rgb, u.adjust);
    // Round to the display's own steps here. Leaving it to the 10-bit drawable would round twice
    // on an 8-bit display and shift every level slightly.
    float3 steps = round(saturate(rgb) / u.dither + noise(position.xy));
    return float4(saturate(steps * u.dither), 1);
}

struct Overlay {
    float4 rect;     // left, top, right, bottom in normalised device coordinates
    uint transfer;   // 0 SDR, 1 PQ, 2 HLG, 3 linear with SDR white at 1.0
};

struct OverlayVertex {
    float4 position [[position]];
    float2 uv;
};

vertex OverlayVertex overlay_vertex(uint id [[vertex_id]], constant Overlay &o [[buffer(0)]]) {
    float2 uv = float2(id & 1, id >> 1);
    return { float4(mix(o.rect.xy, o.rect.zw, uv), 0, 1), uv };
}

// Subtitles are sRGB. On HDR video, put their white at 203 nits (ITU-R BT.2408 reference
// white) instead of at the brightest the display can do.
fragment float4 overlay_fragment(OverlayVertex in [[stage_in]], constant Overlay &o [[buffer(0)]],
                                 texture2d<float> picture [[texture(0)]]) {
    constexpr sampler smooth(filter::linear, address::clamp_to_edge);
    float4 c = picture.sample(smooth, in.uv);
    if (o.transfer == 0 || c.a <= 0) return c;
    float3 rgb = saturate(c.rgb / c.a);
    rgb = select(pow((rgb + 0.055) / 1.055, 2.4), rgb / 12.92, rgb <= 0.04045);
    const float3x3 to2020 = float3x3(float3(0.6274, 0.0691, 0.0164), float3(0.3293, 0.9195, 0.0880), float3(0.0433, 0.0114, 0.8956));
    rgb = saturate(to2020 * rgb);
    if (o.transfer == 1) {
        rgb = nits_to_pq(rgb * sdrWhite);
    } else if (o.transfer == 2) {
        rgb *= 0.26496; // scene light that HLG encodes as 75%
        rgb = select(0.17883277 * log(max(12 * rgb - 0.28466892, 1e-6)) + 0.55991073, sqrt(3 * rgb), rgb <= 1.0 / 12);
    }
    return float4(rgb * c.a, c.a);
}
"""
