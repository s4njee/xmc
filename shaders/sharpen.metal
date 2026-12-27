// Sample shader for xmc: Video > Load Shader…
// Define `picture_shader`. `p.pixel(x, y)` reads the finished picture at an offset in screen pixels.
// Also available: p.at (position in pixels), p.size, p.time (seconds into the file).
float4 picture_shader(Picture p) {
    float4 centre = p.pixel(0, 0);
    float4 around = (p.pixel(-1, 0) + p.pixel(1, 0) + p.pixel(0, -1) + p.pixel(0, 1)) / 4;
    return centre + 0.6 * (centre - around);
}
