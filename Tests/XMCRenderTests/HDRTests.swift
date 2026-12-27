import CFFmpeg
import CoreVideo
import Metal
import simd
import XCTest
@testable import XMCCore
@testable import XMCRender

/// HDR output is linear BT.2020 with SDR white (203 nits) at 1.0. Reference values come from the
/// published formulas, written out again here in double precision.
final class HDRTests: XCTestCase {
    private var renderer: VideoRenderer!
    override func setUpWithError() throws { renderer = try VideoRenderer(device: XCTUnwrap(MTLCreateSystemDefaultDevice())) }

    // MARK: Reference formulas

    private func pqEncode(_ nits: Double) -> Double {
        let p = pow(max(nits, 0) / 10000, 2610.0 / 16384)
        return pow((3424.0 / 4096 + 2413.0 / 128 * p) / (1 + 2392.0 / 128 * p), 2523.0 / 32)
    }
    private func pqDecode(_ e: Double) -> Double {
        let p = pow(max(e, 0), 32 / 2523.0)
        return 10000 * pow(max(p - 3424.0 / 4096, 0) / (2413.0 / 128 - 2392.0 / 128 * p), 16384 / 2610.0)
    }

    /// A flat 10-bit picture from normalised Y'CbCr (0...1 of the full code range).
    private func flat(_ ycc: SIMD3<Double>, _ color: ColorInfo, peak: Double = 1000, vision: XMCDolbyVision? = nil) throws -> VideoFrame {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any], kCVPixelBufferMetalCompatibilityKey: true]
        let format = color.fullRange ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        CVPixelBufferCreate(nil, 16, 16, format, attributes as CFDictionary, &buffer)
        let b = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(b, [])
        for plane in 0..<2 {
            let base = CVPixelBufferGetBaseAddressOfPlane(b, plane)!, stride = CVPixelBufferGetBytesPerRowOfPlane(b, plane)
            for y in 0..<CVPixelBufferGetHeightOfPlane(b, plane) {
                let row = (base + y * stride).assumingMemoryBound(to: UInt16.self)
                for x in 0..<16 {
                    let value = plane == 0 ? ycc.x : x % 2 == 0 ? ycc.y : ycc.z
                    row[x] = UInt16((min(max(value, 0), 1) * 1023).rounded()) << 6
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(b, [])
        return VideoFrame(pixelBuffer: b, pts: 0, duration: 1, color: color, peak: peak, dolbyVision: vision)
    }

    /// BT.2020 limited-range Y'CbCr of non-linear RGB, as normalised codes.
    private func ycc(_ rgb: SIMD3<Double>) -> SIMD3<Double> {
        let y = 0.2627 * rgb.x + 0.678 * rgb.y + 0.0593 * rgb.z
        return SIMD3(64 + 876 * y, 512 + 896 * (rgb.z - y) / 1.8814, 512 + 896 * (rgb.x - y) / 1.4746) / 1023
    }

    private func texture(_ frame: VideoFrame, _ size: Int, headroom: Double, subtitle: SubtitleImage? = nil) throws -> [SIMD3<Double>] {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: VideoRenderer.linearFormat, width: size, height: size, mipmapped: false)
        d.usage = .renderTarget
        d.storageMode = .shared
        let target = try XCTUnwrap(renderer.device.makeTexture(descriptor: d))
        var options = RenderOptions()
        options.headroom = headroom
        options.placement.fill = true
        let commands = try XCTUnwrap(renderer.encode(frame, subtitle: subtitle, into: target, options: options))
        commands.commit()
        commands.waitUntilCompleted()
        var halves = [Float16](repeating: 0, count: size * size * 4)
        target.getBytes(&halves, bytesPerRow: size * 8, from: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0)
        return (0..<size * size).map { (i: Int) -> SIMD3<Double> in
            let at = i * 4
            return SIMD3<Double>(Double(halves[at]), Double(halves[at + 1]), Double(halves[at + 2]))
        }
    }

    /// Nits shown for a grey (or coloured) PQ patch.
    private func shown(_ nits: SIMD3<Double>, peak: Double, headroom: Double) throws -> SIMD3<Double> {
        let color = ColorInfo(matrix: .bt2020, primaries: .bt2020, transfer: .pq, bitDepth: 10)
        let encoded = SIMD3(pqEncode(nits.x), pqEncode(nits.y), pqEncode(nits.z))
        return try texture(flat(ycc(encoded), color, peak: peak), 16, headroom: headroom)[8 * 16 + 8] * 203
    }

    // MARK: Tests

    func testPQIsExactWhenTheDisplayIsBrightEnough() throws {
        for nits in [1.0, 10, 100, 203, 500, 1000] {
            // One 10-bit step is about 1% in PQ; allow a step and a half.
            let result = try shown(SIMD3(repeating: nits), peak: 1000, headroom: 1000 / 203)
            for c in 0..<3 { XCTAssertEqual(result[c], nits, accuracy: max(0.05, nits * 0.018), "\(nits) nits") }
        }
        let colour = try shown(SIMD3(400, 100, 20), peak: 1000, headroom: 5)
        XCTAssertEqual(colour.x, 400, accuracy: 10)
        XCTAssertEqual(colour.y, 100, accuracy: 3)
        XCTAssertEqual(colour.z, 20, accuracy: 1)
    }

    func testToneMappingKeepsDetailAndNeverClips() throws {
        for (peak, headroom) in [(1000.0, 1.0), (4000, 1), (1000, 2), (4000, 3)] {
            let limit = 203 * headroom
            var last = 0.0
            for step in 1...40 {
                let nits = pqDecode(pqEncode(peak) * Double(step) / 40)
                let result = try shown(SIMD3(repeating: nits), peak: peak, headroom: headroom).x
                XCTAssertGreaterThan(result, last, "brighter input must stay brighter: \(nits) of \(peak) nits at \(headroom)x")
                XCTAssertLessThanOrEqual(result, limit * 1.005)
                last = result
            }
            XCTAssertEqual(last, limit, accuracy: limit * 0.02, "the brightest level reaches the display's peak")
            // Dark and middle tones are left alone below the knee.
            XCTAssertEqual(try shown(SIMD3(repeating: 5), peak: peak, headroom: headroom).x, 5, accuracy: 0.15)
        }
        // Compared with the formula of ITU-R BT.2390 (hermite spline), 1000 nits on an SDR display.
        let top = pqEncode(1000), end = pqEncode(203) / top, knee = 1.5 * end - 0.5
        for nits in [50.0, 100, 200, 400, 800] {
            var e = pqEncode(nits) / top
            if e > knee {
                let t = (e - knee) / (1 - knee)
                e = (2 * pow(t, 3) - 3 * t * t + 1) * knee + (pow(t, 3) - 2 * t * t + t) * (1 - knee) + (-2 * pow(t, 3) + 3 * t * t) * end
            }
            let expected = pqDecode(e * top)
            XCTAssertEqual(try shown(SIMD3(repeating: nits), peak: 1000, headroom: 1).x, expected, accuracy: expected * 0.02)
        }
        // Hue: the ratio between channels survives.
        let colour = try shown(SIMD3(900, 300, 90), peak: 1000, headroom: 1)
        XCTAssertEqual(colour.x / colour.y, 3, accuracy: 0.1)
        XCTAssertEqual(colour.y / colour.z, 300 / 90, accuracy: 0.15)
    }

    func testHLG() throws {
        let color = ColorInfo(matrix: .bt2020, primaries: .bt2020, transfer: .hlg, bitDepth: 10)
        // BT.2408: 75% HLG is reference white, 203 nits on a 1000 nit display. 100% is the peak.
        for (signal, nits) in [(0.75, 203.0), (1.0, 1000), (0.5, 50.7)] {
            let result = try texture(flat(ycc(SIMD3(repeating: signal)), color), 16, headroom: 5)[100] * 203
            XCTAssertEqual(result.x, nits, accuracy: nits * 0.02, "\(signal)")
        }
        XCTAssertEqual(try texture(flat(ycc(SIMD3(repeating: 1)), color), 16, headroom: 1)[100].x, 1, accuracy: 0.02)
    }

    func testSubtitlesStayAtSDRWhite() throws {
        let image = SubtitleImage(pixels: [UInt8](repeating: 255, count: 4 * 4 * 4), width: 4, height: 4, x: 4, y: 4, displayWidth: 8, displayHeight: 8)
        let color = ColorInfo(matrix: .bt2020, primaries: .bt2020, transfer: .pq, bitDepth: 10)
        let pixels = try texture(flat(ycc(SIMD3(repeating: pqEncode(1000))), color), 16, headroom: 5, subtitle: image)
        for c in 0..<3 { XCTAssertEqual(pixels[8 * 16 + 8][c], 1, accuracy: 0.01) }
        XCTAssertGreaterThan(pixels[0].x, 4.5)
    }

    /// Encodes known light the way a profile 5 file does, with every kind of curve, and expects it back.
    func testDolbyVisionProfile5() throws {
        // IPT-like signal to L'M'S'.
        let nonlinear = simd_double3x3(rows: [SIMD3(1, 0.0975689, 0.205226), SIMD3(1, -0.1138765, 0.133217), SIMD3(1, 0.0326151, -0.6768871)])
        let toRGB = simd_double3x3(rows: [SIMD3(3.064397, -2.165961, 0.101557), SIMD3(-0.656130, 1.785569, -0.129440), SIMD3(0.017361, -0.047245, 1.029890)])
        var v = XMCDolbyVision()
        withUnsafeMutableBytes(of: &v.nonlinear) { let p = $0.bindMemory(to: Float.self); for i in 0..<9 { p[i] = Float(nonlinear.transpose[i / 3][i % 3]) } }
        withUnsafeMutableBytes(of: &v.linear) { let p = $0.bindMemory(to: Float.self); for i in 0..<9 { p[i] = Float(toRGB.transpose[i / 3][i % 3]) } }
        v.offset = (0, 0.5, 0.5)
        v.pieces = (2, 1, 1)
        withUnsafeMutableBytes(of: &v.pivots) { let p = $0.bindMemory(to: Float.self); (p[0], p[1], p[2]) = (0, 0.5, 1); (p[9], p[10]) = (0, 1); (p[18], p[19]) = (0, 1) }
        // Intensity: stored as x with I = 0.8x below the middle and 1.2x - 0.2 above it.
        withUnsafeMutableBytes(of: &v.poly) { raw in
            let p = raw.bindMemory(to: Float.self)
            (p[0], p[1], p[2]) = (0, 0.8, 0)
            (p[3], p[4], p[5]) = (-0.2, 1.2, 0)
            p[24 + 1] = 1 // second component unchanged
        }
        // Third component by regression: z + 0.1 * x * y - 0.05 * x^2.
        withUnsafeMutableBytes(of: &v.mmr_order) { $0.bindMemory(to: Int32.self)[16] = 2 }
        withUnsafeMutableBytes(of: &v.mmr) { raw in
            let p = raw.bindMemory(to: Float.self), third = 2 * 8 * 3 * 7
            p[third + 2] = 1; p[third + 3] = 0.1; p[third + 7] = -0.05
        }
        let color = ColorInfo(matrix: .bt2020, primaries: .bt2020, transfer: .pq, fullRange: true, bitDepth: 10)
        for nits in [SIMD3(100.0, 100, 100), SIMD3(500, 200, 50), SIMD3(20, 90, 300), SIMD3(900, 900, 700)] {
            let lms = toRGB.inverse * nits
            let ipt = nonlinear.inverse * SIMD3(pqEncode(lms.x), pqEncode(lms.y), pqEncode(lms.z)) + SIMD3(0, 0.5, 0.5)
            let x = ipt.x < 0.4 ? ipt.x / 0.8 : (ipt.x + 0.2) / 1.2, y = ipt.y
            let stored = SIMD3(x, y, ipt.z - 0.1 * x * y + 0.05 * x * x)
            let result = try texture(flat(stored, color, vision: v), 16, headroom: 5)[100] * 203
            for c in 0..<3 { XCTAssertEqual(result[c], nits[c], accuracy: max(1.5, nits.max() * 0.03), "\(nits)") }
        }
    }

    /// A profile 8.1 film shows nearly the same picture with and without its Dolby Vision data,
    /// so it checks the whole chain from the bitstream on. Set XMC_DV8_CLIP to run it.
    func testRealProfile8FilmMatchesItsBaseLayer() throws {
        guard let path = ProcessInfo.processInfo.environment["XMC_DV8_CLIP"] else { throw XCTSkip("XMC_DV8_CLIP is not set") }
        let url = URL(fileURLWithPath: path)
        func frames(_ apply: Bool) throws -> [VideoFrame] {
            let file = try MediaFile(url: url)
            let video = try VideoDecoder(stream: file.videoStream!, startTime: file.startTime, info: file.info.video!)
            video.appliesDolbyVision = apply
            var all = [VideoFrame](), count = 0
            while count < 400, let packet = av_packet_alloc() {
                defer { PacketBuffer.release(packet) }
                guard av_read_frame(file.context, packet) >= 0 else { break }
                guard packet.pointee.stream_index == file.videoStream!.pointee.index else { continue }
                _ = video.decodeFrames(packet) { if count % 80 == 40 { all.append($0) }; count += 1; return true }
            }
            return all
        }
        let base = try frames(false), vision = try frames(true)
        XCTAssertEqual(base.count, vision.count)
        for (a, b) in zip(base, vision) {
            XCTAssertNil(a.dolbyVision)
            XCTAssertNotNil(b.dolbyVision)
            XCTAssertTrue(a.isHardware)
            let x = try texture(a, 256, headroom: 5), y = try texture(b, 256, headroom: 5)
            let level = x.map { $0.sum() }.reduce(0, +) / Double(x.count) / 3 * 203
            // Compared in PQ, which matches what the eye notices.
            let difference = zip(x, y).map { p, q in (0..<3).map { abs(pqEncode(p[$0] * 203) - pqEncode(q[$0] * 203)) }.max()! }.sorted()
            print(String(format: "DV8 %.2f s: mean %.1f nits, peak %.0f, PQ difference median %.4f p99 %.4f", a.pts, level, a.peak, difference[difference.count / 2], difference[difference.count * 99 / 100]))
            XCTAssertLessThan(difference[difference.count / 2], 0.01)
            XCTAssertLessThan(difference[difference.count * 99 / 100], 0.03)
        }
    }
}
