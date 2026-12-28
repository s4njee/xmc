import CoreVideo
import Metal
import simd
import XCTest
@testable import XMCCore
@testable import XMCRender

final class RendererTests: XCTestCase {
    /// Textbook conversion from integer code values, written independently of the shader maths.
    private func reference(_ y: Double, _ cb: Double, _ cr: Double, kr: Double, kb: Double, full: Bool, depth: Int) -> SIMD3<Double> {
        let s = Double(1 << (depth - 8)), top = Double((1 << depth) - 1)
        let l = full ? y / top : (y - 16 * s) / (219 * s)
        let b = (cb - 128 * s) / (full ? top : 224 * s), r = (cr - 128 * s) / (full ? top : 224 * s)
        let red = l + 2 * (1 - kr) * r, blue = l + 2 * (1 - kb) * b
        let green = (l - kr * red - kb * blue) / (1 - kr - kb)
        return simd_clamp(SIMD3(red, green, blue), .zero, .one)
    }

    private func makeFrame(_ color: ColorInfo, format: OSType, width: Int = 16, height: Int = 16, rotation: Int = 0, mirrored: Bool = false,
                           fill: (Int, Int, Int) -> Int) throws -> VideoFrame {
        var made: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any], kCVPixelBufferMetalCompatibilityKey: true]
        CVPixelBufferCreate(nil, width, height, format, attributes as CFDictionary, &made)
        let buffer = try XCTUnwrap(made)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        for plane in 0..<2 {
            let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane)!, stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
            for y in 0..<CVPixelBufferGetHeightOfPlane(buffer, plane) {
                for x in 0..<CVPixelBufferGetWidthOfPlane(buffer, plane) {
                    for c in 0..<(plane == 0 ? 1 : 2) {
                        let i = plane == 0 ? x : x * 2 + c, code = fill(plane + c, x, y)
                        if color.bitDepth > 8 {
                            base.storeBytes(of: UInt16(code << (16 - color.bitDepth)), toByteOffset: y * stride + i * 2, as: UInt16.self)
                        } else {
                            base.storeBytes(of: UInt8(code), toByteOffset: y * stride + i, as: UInt8.self)
                        }
                    }
                }
            }
        }
        return VideoFrame(pixelBuffer: buffer, pts: 0, duration: 1, color: color, rotation: rotation, isMirrored: mirrored)
    }

    /// Renders and reads back 10-bit RGB code values.
    private func render(_ frame: VideoFrame?, subtitle: SubtitleImage? = nil, width: Int = 16, height: Int = 16, options: RenderOptions = RenderOptions()) throws -> (Int, Int) -> SIMD3<Double> {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try VideoRenderer(device: device)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: VideoRenderer.outputFormat, width: width, height: height, mipmapped: false)
        descriptor.usage = .renderTarget
        descriptor.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let commands = try XCTUnwrap(renderer.encode(frame, subtitle: subtitle, into: texture, options: options))
        commands.commit()
        commands.waitUntilCompleted()
        XCTAssertNil(commands.error)
        var pixels = [UInt32](repeating: 0, count: width * height)
        texture.getBytes(&pixels, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        return { x, y in
            let p = pixels[y * width + x]
            return SIMD3(Double(p >> 20 & 1023), Double(p >> 10 & 1023), Double(p & 1023))
        }
    }

    /// For Picture in Picture, subtitles go into the frames. Everything around them must stay.
    func testBurningASubtitleIntoAFrame() throws {
        let sdr = ColorInfo(matrix: .bt709, primaries: .bt709, transfer: .sdr, bitDepth: 8), sd = ColorInfo(matrix: .bt601, primaries: .bt601, transfer: .sdr, bitDepth: 8)
        let pq = ColorInfo(matrix: .bt2020, primaries: .bt2020, transfer: .pq, bitDepth: 10), hlg = ColorInfo(matrix: .bt2020, primaries: .bt2020, transfer: .hlg, bitDepth: 10)
        let small = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, deep = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        // White on HDR video is 203 nits: 58% in PQ and 75% in HLG.
        for (name, color, format, aspect, white) in [("SDR", sdr, small, 1.0, 1.0), ("DVD", sd, small, 2.0, 1.0), ("HDR", pq, deep, 1.0, 0.5807), ("HLG", hlg, deep, 1.0, 0.75)] {
            let unit = color.bitDepth == 10 ? 4 : 1
            let made = try makeFrame(color, format: format, width: 64, height: 32) { c, x, y in [40 + x * 2 + y, 100 + x, 150 - y][c] * unit }
            let frame = VideoFrame(pixelBuffer: made.pixelBuffer, pts: 0, duration: 1, color: color, pixelAspect: aspect)
            XCTAssertEqual(SubtitleBurner.geometry(frame).viewWidth, Int(64 * aspect), name)
            // White at half strength on the left and full on the right: 16x8 of the frame's pixels, at (24, 16).
            var pixels = [UInt8](repeating: 255, count: 16 * 8 * 4)
            for i in 0..<16 * 8 where i % 16 < 8 { for c in 0..<4 { pixels[i * 4 + c] = 128 } }
            let image = SubtitleImage(pixels: pixels, width: 16, height: 8, x: 24 * aspect, y: 16, displayWidth: 16 * aspect, displayHeight: 8)
            let before = [codes(frame.pixelBuffer, 0, color.bitDepth), codes(frame.pixelBuffer, 1, color.bitDepth)]
            let result = try XCTUnwrap(SubtitleBurner().burn(image, into: frame), name)
            XCTAssertEqual(CVPixelBufferGetPixelFormatType(result), format, name)
            XCTAssertEqual(codes(frame.pixelBuffer, 0, color.bitDepth), before[0], "\(name): the original changed")
            for plane in 0..<2 {
                let after = codes(result, plane, color.bitDepth), step = plane + 1
                let level: Double = plane == 0 ? 16 + 219 * white : 128
                let wanted: Double = level * Double(unit)
                for y in 0..<32 / step { for x in 0..<64 / step { for c in 0..<step {
                    let old = Double(before[plane][y][x * step + c]), new = Double(after[y][x * step + c])
                    let inside: Bool = (24..<40).contains(x * step) && (16..<24).contains(y * step)
                    let covered: Double = !inside ? 0 : x * step < 32 ? 128.0 / 255 : 1
                    let expected: Double = old * (1 - covered) + wanted * covered
                    XCTAssertEqual(new, expected, accuracy: covered == 0 ? 0 : Double(unit), "\(name) plane \(plane) at \(x), \(y)")
                } } }
            }
        }
        // A red one, at an odd place that sticks out of the picture.
        let frame = try makeFrame(sdr, format: small, width: 64, height: 32) { c, _, _ in c == 0 ? 60 : 128 }
        let redPixels: [UInt8] = (0..<400).map { $0 % 4 < 2 ? 0 : 255 }
        let red = SubtitleImage(pixels: redPixels, width: 10, height: 10, x: 57, y: 25, displayWidth: 10, displayHeight: 10)
        let result = try XCTUnwrap(SubtitleBurner().burn(red, into: frame))
        XCTAssertEqual(codes(result, 0, 8)[28][60], 63, accuracy: 1) // 16 + 219 * 0.2126
        XCTAssertEqual(codes(result, 1, 8)[14][60], 102, accuracy: 1)
        XCTAssertEqual(codes(result, 1, 8)[14][61], 240, accuracy: 1)
        XCTAssertEqual(codes(result, 0, 8)[24][60], 60)
        XCTAssertEqual(codes(result, 0, 8)[28][56], 60)
    }

    /// 4K HDR at 60 fps leaves 16 ms for a frame. Needs `swift test -c release -Xswiftc -enable-testing`.
    func testBurningIsFastEnoughFor4K() throws {
        #if DEBUG
        throw XCTSkip("only an optimised build says anything about speed")
        #else
        let color = ColorInfo(matrix: .bt2020, primaries: .bt2020, transfer: .pq, bitDepth: 10)
        let frame = try makeFrame(color, format: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, width: 3840, height: 2160) { c, x, _ in c == 0 ? 200 + x % 500 : 512 }
        // Two long lines: a third of it covered.
        var pixels = [UInt8](repeating: 0, count: 3000 * 400 * 4)
        for i in stride(from: 0, to: 3000 * 400, by: 3) {
            let grey = UInt8(i % 256)
            for c in 0..<4 { pixels[i * 4 + c] = grey }
        }
        let burner = SubtitleBurner()
        var times: [Double] = []
        for _ in 0..<3 {
            let image = SubtitleImage(pixels: pixels, width: 3000, height: 400, x: 420, y: 1700, displayWidth: 3000, displayHeight: 400)
            for _ in 0..<20 {
                let start = CFAbsoluteTimeGetCurrent()
                XCTAssertNotNil(burner.burn(image, into: frame))
                times.append((CFAbsoluteTimeGetCurrent() - start) * 1000)
            }
        }
        let new = stride(from: 0, to: 60, by: 20).map { times[$0] }.max()!, usual = times.sorted()[30]
        print(String(format: "BURN 4K: %.1f ms a frame, %.1f ms for a new subtitle", usual, new))
        XCTAssertLessThan(usual, 12)
        #endif
    }

    private func codes(_ buffer: CVPixelBuffer, _ plane: Int, _ depth: Int) -> [[Int]] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane)!, stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
        return (0..<CVPixelBufferGetHeightOfPlane(buffer, plane)).map { y in
            (0..<CVPixelBufferGetWidthOfPlane(buffer, plane) * (plane + 1)).map { x in
                depth > 8 ? Int(base.load(fromByteOffset: y * stride + x * 2, as: UInt16.self)) >> (16 - depth) : Int(base.load(fromByteOffset: y * stride + x, as: UInt8.self))
            }
        }
    }

    func testAdjustments() throws {
        let color = ColorInfo(matrix: .bt709, primaries: .bt709, transfer: .sdr, bitDepth: 8)
        let codes = [100, 110, 150]
        let frame = try makeFrame(color, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) { c, _, _ in codes[c] }
        let plain = reference(100, 110, 150, kr: 0.2126, kb: 0.0722, full: false, depth: 8)
        for (b, c, s, g) in [(0.1, 1.0, 1.0, 1.0), (0, 1.5, 1, 1), (0, 1, 0, 1), (0, 1, 1.8, 1), (0, 1, 1, 2), (-0.05, 1.2, 0.5, 0.8)] {
            var options = RenderOptions()
            (options.adjustments.brightness, options.adjustments.contrast, options.adjustments.saturation, options.adjustments.gamma) = (b, c, s, g)
            let e = SIMD3(pow(plain.x, 1 / g), pow(plain.y, 1 / g), pow(plain.z, 1 / g)) * c - SIMD3(repeating: 0.5 * c - 0.5 - b)
            let grey = 0.2126 * e.x + 0.7152 * e.y + 0.0722 * e.z
            let expected = simd_clamp(SIMD3(repeating: grey) + (e - SIMD3(repeating: grey)) * s, .zero, .one) * 1023
            let shown = try render(frame, options: options)(8, 8)
            for i in 0..<3 { XCTAssertEqual(shown[i], expected[i], accuracy: 4, "\((b, c, s, g))") }
        }
    }

    func testUserShaders() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let color = ColorInfo(matrix: .bt709, primaries: .bt709, transfer: .sdr, bitDepth: 8)
        // An edge between two greys in the middle.
        let frame = try makeFrame(color, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, width: 32, height: 32) { c, x, _ in c == 0 ? (x < 16 ? 80 : 160) : 128 }
        var options = RenderOptions()
        let before = try render(frame, width: 32, height: 32, options: options)
        let sample = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../shaders/sharpen.metal").standardizedFileURL
        options.shader = try UserShader(contentsOf: sample, device: device)
        let after = try render(frame, width: 32, height: 32, options: options)
        XCTAssertEqual(after(4, 16).x, before(4, 16).x, accuracy: 2, "flat areas stay")
        let step = before(16, 16).x - before(15, 16).x
        XCTAssertEqual(after(15, 16).x, before(15, 16).x - 0.15 * step, accuracy: 4)
        XCTAssertEqual(after(16, 16).x, before(16, 16).x + 0.15 * step, accuracy: 4)
        // Subtitles go on top, untouched.
        let white = SubtitleImage(pixels: [UInt8](repeating: 255, count: 64), width: 4, height: 4, x: 8, y: 8, displayWidth: 16, displayHeight: 16)
        XCTAssertEqual(try render(frame, subtitle: white, width: 32, height: 32, options: options)(15, 16), SIMD3(repeating: 1023))
        XCTAssertThrowsError(try UserShader(source: "nonsense", name: "x", device: device)) { XCTAssertTrue(($0 as? RenderError)?.message.contains("1:") == true, "\($0)") }
    }

    func testColoursMatchReferenceForEveryMatrixRangeAndDepth() throws {
        let matrices: [(ColorInfo.Matrix, Double, Double)] = [(.bt601, 0.299, 0.114), (.bt709, 0.2126, 0.0722), (.bt2020, 0.2627, 0.0593)]
        let formats: [(Int, Bool, OSType)] = [
            (8, false, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange), (8, true, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
            (10, false, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange), (10, true, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange),
        ]
        // Black, white, grey, and a few saturated and out-of-gamut colours, as 8-bit codes.
        let patches = [(16, 128, 128), (235, 128, 128), (126, 128, 128), (81, 90, 240), (145, 54, 34), (41, 240, 110), (200, 60, 180)]
        for (matrix, kr, kb) in matrices {
            for (depth, full, format) in formats {
                for (y, cb, cr) in patches {
                    let s = 1 << (depth - 8), codes = [y * s, cb * s, cr * s]
                    let color = ColorInfo(matrix: matrix, fullRange: full, bitDepth: depth)
                    let pixel = try render(makeFrame(color, format: format) { plane, _, _ in codes[plane] })(8, 8)
                    let expected = reference(Double(codes[0]), Double(codes[1]), Double(codes[2]), kr: kr, kb: kb, full: full, depth: depth) * 1023
                    XCTAssertLessThanOrEqual(simd_reduce_max(abs(pixel - expected)), 1, "\(matrix) \(depth)-bit full=\(full) \(codes): \(pixel) vs \(expected)")
                }
            }
        }
    }

    func testLeftSitedChromaLinesUpWithLuma() throws {
        // Chroma ramps by 8 codes per chroma sample. Left-sited chroma sample i belongs exactly
        // to luma column 2i, so even columns must reproduce the stored value unblended.
        let color = ColorInfo(chromaSiteX: 0, chromaSiteY: 0.5)
        let pixel = try render(makeFrame(color, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) { plane, x, _ in plane == 2 ? 100 + 8 * x : 128 })
        for i in 1..<7 {
            let expected = reference(128, 128, Double(100 + 8 * i), kr: 0.2126, kb: 0.0722, full: false, depth: 8) * 1023
            XCTAssertLessThanOrEqual(abs(pixel(2 * i, 8).x - expected.x), 1.5, "column \(2 * i)")
        }
    }

    func testPictureIsUprightAndNotMirrored() throws {
        // Bright only in the top-left quarter.
        let frame = try makeFrame(ColorInfo(), format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) { plane, x, y in
            plane > 0 ? 128 : x < 8 && y < 8 ? 235 : 16
        }
        let pixel = try render(frame)
        XCTAssertEqual(pixel(2, 2), SIMD3(repeating: 1023))
        for (x, y) in [(13, 2), (2, 13), (13, 13)] { XCTAssertEqual(pixel(x, y), .zero) }
    }

    func testRotationAndMirroring() throws {
        // A 16x8 picture, bright only in its top-left 8x4 corner.
        func picture(_ rotation: Int, _ mirrored: Bool) throws -> VideoFrame {
            try makeFrame(ColorInfo(), format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, width: 16, height: 8,
                          rotation: rotation, mirrored: mirrored) { plane, x, y in plane > 0 ? 128 : x < 8 && y < 4 ? 235 : 16 }
        }
        // Which corner is bright afterwards: (right, bottom).
        let cases: [(Int, Bool, Bool, Bool)] = [
            (0, false, false, false), (90, false, true, false), (180, false, true, true), (270, false, false, true),
            (0, true, true, false), (90, true, true, true), (180, true, false, true), (270, true, false, false),
        ]
        for (rotation, mirrored, right, bottom) in cases {
            let turned = rotation % 180 == 90, w = turned ? 8 : 16, h = turned ? 16 : 8
            let pixel = try render(picture(rotation, mirrored), width: w, height: h)
            for (isRight, isBottom) in [(false, false), (true, false), (false, true), (true, true)] {
                let value = pixel(isRight ? w - 2 : 1, isBottom ? h - 2 : 1).x
                XCTAssertEqual(value, isRight == right && isBottom == bottom ? 1023 : 0, accuracy: 1, "\(rotation) mirrored=\(mirrored)")
            }
        }
    }

    func testFillCropsInsteadOfLetterboxing() throws {
        let frame = try makeFrame(ColorInfo(), format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, width: 32, height: 16) { plane, x, _ in
            plane > 0 ? 128 : x < 8 || x >= 24 ? 235 : 126 // bright sides, grey middle
        }
        var options = RenderOptions()
        options.placement.fill = true
        let pixel = try render(frame, options: options)
        for x in [1, 8, 14] { XCTAssertEqual(pixel(x, 1).x, 1023 * 110 / 219, accuracy: 12, "only the middle is visible") }
    }

    /// A film with black bars in the picture: cropping removes them, turned video included.
    func testCropRemovesBarsInThePicture() throws {
        var placement = Placement()
        placement.crop = 2
        let wide = try XCTUnwrap(placement.layout(pictureWidth: 1600, pictureHeight: 1000, viewWidth: 800, viewHeight: 400))
        XCTAssertEqual([wide.x, wide.y, wide.width, wide.height], [0, 0, 800, 400])
        XCTAssertEqual([wide.cropX, wide.cropWidth], [0, 1])
        XCTAssertEqual(wide.cropY, 0.1, accuracy: 1e-9)
        XCTAssertEqual(wide.cropHeight, 0.8, accuracy: 1e-9)
        placement.crop = 1 // narrower than the picture: the sides go
        let narrow = try XCTUnwrap(placement.layout(pictureWidth: 1600, pictureHeight: 1000, viewWidth: 800, viewHeight: 400))
        XCTAssertEqual(narrow.width, 400)
        XCTAssertEqual(narrow.cropWidth, 0.625, accuracy: 1e-9)
        placement.zoom = 2
        let zoomed = try XCTUnwrap(placement.layout(pictureWidth: 1600, pictureHeight: 1000, viewWidth: 800, viewHeight: 400))
        XCTAssertEqual(zoomed.cropX + zoomed.cropWidth / 2, 0.5, accuracy: 1e-9)
        XCTAssertEqual(zoomed.cropHeight, 0.5, accuracy: 1e-9)

        let frame = try makeFrame(ColorInfo(), format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, width: 32, height: 32) { plane, _, y in
            plane > 0 ? 128 : y < 8 || y >= 24 ? 16 : 126 // black bars, grey middle
        }
        var options = RenderOptions()
        options.placement.crop = 2
        let pixel = try render(frame, width: 32, height: 16, options: options)
        for y in [1, 8, 14] { XCTAssertEqual(pixel(16, y).x, 1023 * 110 / 219, accuracy: 12, "row \(y) shows the middle") }
    }

    /// What the decoder wrote is what the GPU reads: the same memory, on every plane.
    func testDecodedPicturesReachTheGPUWithoutACopy() throws {
        let media = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("samples/media")
        let renderer = try VideoRenderer(device: try XCTUnwrap(MTLCreateSystemDefaultDevice()))
        for (name, formats) in [("h264_aac_24.mp4", [MTLPixelFormat.r8Unorm, .rg8Unorm]), ("hevc10_eac3_60.mkv", [.r16Unorm, .rg16Unorm])] {
            let url = media.appendingPathComponent(name)
            try XCTSkipUnless(FileManager.default.fileExists(atPath: url.path), "run scripts/make-samples.sh")
            let frame = try XCTUnwrap(FrameGrabber(url: url).grab(1))
            let surface = try XCTUnwrap(CVPixelBufferGetIOSurface(frame.pixelBuffer)?.takeUnretainedValue(), name)
            for (plane, format) in formats.enumerated() {
                let texture = try XCTUnwrap(renderer.texture(frame.pixelBuffer, format, plane: plane).flatMap(CVMetalTextureGetTexture))
                XCTAssertEqual(texture.iosurface.map(IOSurfaceGetID), IOSurfaceGetID(surface), "\(name), plane \(plane)")
                XCTAssertEqual(texture.iosurfacePlane, plane)
            }
        }
    }

    func testRefreshEstimateFollowsTheDisplay() throws {
        var estimate = RefreshEstimate(), time = 100.0
        func run(_ hz: Double, _ callbacks: Int, skipping every: Int = .max) -> Double? {
            var last: Double?
            for i in 1...callbacks { time += (i % every == 0 ? 2 : 1) / hz; last = estimate.add(time) }
            return last.map { 1 / $0 }
        }
        XCTAssertNil(run(165, 5), "too early to tell")
        XCTAssertEqual(try XCTUnwrap(run(165, 20)), 165, accuracy: 0.1)
        XCTAssertEqual(try XCTUnwrap(run(60, 32)), 60, accuracy: 0.1, "a slower display, within half a second")
        XCTAssertEqual(try XCTUnwrap(run(60, 60, skipping: 2)), 60, accuracy: 0.1, "every second callback late")
        time += 30 // paused
        XCTAssertEqual(try XCTUnwrap(run(120, 40)), 120, accuracy: 0.1)
        estimate = RefreshEstimate(shortest: 1.0 / 60)
        XCTAssertEqual(try XCTUnwrap(run(165, 40)), 60, accuracy: 0.1, "called at another display's rate")
        XCTAssertEqual(try XCTUnwrap(run(59.94, 40)), 59.94, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(run(48, 40)), 48, accuracy: 0.1, "variable refresh rates go lower")
    }

    /// Contrast of a fine stripe pattern after halving its size, relative to the original.
    private func stripeContrast(cyclesPerPixel f: Double, vertical: Bool, filter: ScalingFilter) throws -> Double {
        let frame = try makeFrame(ColorInfo(fullRange: true), format: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, width: 256, height: 256) { plane, x, y in
            plane > 0 ? 128 : Int((127.5 + 100 * sin(2 * .pi * f * Double(vertical ? y : x))).rounded())
        }
        var options = RenderOptions()
        options.filter = filter
        let pixel = try render(frame, width: 128, height: 128, options: options)
        // Amplitude at the stripes' own frequency, over 50 pixels: a whole number of cycles for
        // every frequency used here, and independent of where the samples fall on the wave.
        var re = 0.0, im = 0.0
        for i in 0..<50 {
            let value = vertical ? pixel(64, 39 + i).x : pixel(39 + i, 64).x
            re += value * cos(2 * .pi * 2 * f * Double(i))
            im += value * sin(2 * .pi * 2 * f * Double(i))
        }
        return 2 / 50 * (re * re + im * im).squareRoot() / (1023 * 100 / 255)
    }

    /// Half size can only hold up to 0.25 cycles per source pixel. Finer stripes must fade to grey;
    /// coming back as coarser ones would be moire. The expected contrast is the frequency response
    /// of each ideal kernel at 2:1, computed independently of the player's code.
    func testDownscalingMatchesEachFiltersTheoreticalResponse() throws {
        let expected: [(ScalingFilter, [Double: Double])] = [
            (.lanczos, [0.1: 1.0127, 0.2: 0.8231, 0.33: 0.0578, 0.4: 0.0100, 0.45: 0.0054]),
            (.bicubic, [0.1: 0.9717, 0.2: 0.7091, 0.33: 0.1699, 0.4: 0.0333, 0.45: 0.0040]),
            (.bilinear, [0.1: 0.8602, 0.2: 0.5295, 0.33: 0.1319, 0.4: 0.0295, 0.45: 0.0038]),
        ]
        for (filter, response) in expected {
            for (f, contrast) in response {
                for vertical in [false, true] {
                    // 8-bit source steps and dithering add up to about 0.01 peak to peak.
                    XCTAssertEqual(try stripeContrast(cyclesPerPixel: f, vertical: vertical, filter: filter), contrast,
                                   accuracy: 0.012, "\(filter) at \(f), vertical=\(vertical)")
                }
            }
        }
    }

    func testEnlargingDoesNotShiftOrRing() throws {
        let edge = try makeFrame(ColorInfo(), format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) { plane, x, _ in
            plane > 0 ? 128 : x < 8 ? 60 : 200
        }
        let pixel = try render(edge, width: 64, height: 64)
        let dark = 1023.0 * 44 / 219, bright = 1023.0 * 184 / 219
        for x in 0..<64 {
            XCTAssertGreaterThan(pixel(x, 32).x, dark - 25, "column \(x)")
            XCTAssertLessThan(pixel(x, 32).x, bright + 25, "column \(x)")
        }
        XCTAssertEqual(pixel(31, 32).x + pixel(32, 32).x, dark + bright, accuracy: 20) // the edge stays centred
    }

    func testDitheringKeepsGradientsOnAnEightBitDisplay() throws {
        // A level that falls between two 8-bit steps: the average must survive quantising to 8 bits.
        let frame = try makeFrame(ColorInfo(bitDepth: 10), format: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, width: 64, height: 64) { plane, _, _ in
            plane > 0 ? 512 : 405
        }
        var options = RenderOptions()
        options.displayBits = 8
        let pixel = try render(frame, width: 64, height: 64, options: options)
        let exact = Double(405 - 64) / 876 * 255
        var sum = 0.0, levels = Set<Double>()
        for y in 0..<64 { for x in 0..<64 { let v = (pixel(x, y).x / 1023 * 255).rounded(); sum += v; levels.insert(v) } }
        XCTAssertEqual(sum / 4096, exact, accuracy: 0.06)
        XCTAssertEqual(levels.count, 2)
    }

    func testSubtitlesBlendAtTheRightPlaceAndBrightness() throws {
        // Left half opaque white, right half half-transparent black, over mid grey.
        var pixels = [UInt8]()
        for _ in 0..<4 { for x in 0..<8 { pixels += x < 4 ? [255, 255, 255, 255] : [0, 0, 0, 128] } }
        let image = SubtitleImage(pixels: pixels, width: 8, height: 4, x: 4, y: 10, displayWidth: 8, displayHeight: 4)
        let cases: [(ColorInfo.Transfer, Double)] = [(.sdr, 1), (.pq, 0.5807), (.hlg, 0.75)] // white at 203 nits in PQ, 75% in HLG
        for (transfer, white) in cases {
            let color = ColorInfo(matrix: .bt709, transfer: transfer)
            let grey = try makeFrame(color, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) { plane, _, _ in plane > 0 ? 128 : 126 }
            let plain = try render(grey), pixel = try render(grey, subtitle: image)
            let background = plain(1, 1).x
            for channel in 0..<3 { XCTAssertEqual(pixel(5, 11)[channel], white * 1023, accuracy: 3, "\(transfer) white") }
            XCTAssertEqual(pixel(10, 11).x, background * 127 / 255, accuracy: 4)
            for (x, y) in [(3, 11), (12, 11), (6, 9), (6, 14)] { XCTAssertEqual(pixel(x, y).x, background, accuracy: 2, "outside at \(x),\(y)") }
        }
    }

    func testScreenshotsKeepSizeColourAndProfile() throws {
        for (transfer, profile) in [(ColorInfo.Transfer.sdr, CGColorSpace.itur_709), (.pq, CGColorSpace.itur_2100_PQ)] {
            let color = ColorInfo(transfer: transfer, bitDepth: 10)
            let frame = try makeFrame(color, format: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, width: 32, height: 16) { plane, _, _ in plane > 0 ? 512 : 502 }
            let image = try XCTUnwrap(try VideoRenderer(device: XCTUnwrap(MTLCreateSystemDefaultDevice())).image(of: frame))
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("xmc-\(UUID().uuidString).png")
            defer { try? FileManager.default.removeItem(at: file) }
            try VideoRenderer.writePNG(image, to: file)
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(file as CFURL, nil)), saved = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual([saved.width, saved.height, saved.bitsPerComponent], [32, 16, 16])
            XCTAssertEqual(saved.colorSpace?.name, profile)
            let bytes = try XCTUnwrap(saved.dataProvider?.data as Data?)
            let little = saved.bitmapInfo.contains(.byteOrder16Little)
            let value = little ? Int(bytes[0]) | Int(bytes[1]) << 8 : Int(bytes[1]) | Int(bytes[0]) << 8
            XCTAssertEqual(Double(value) / 65535, Double(502 - 64) / 876, accuracy: 0.002)
        }
    }

    func testLetterboxing() throws {
        let white = try makeFrame(ColorInfo(), format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) { plane, _, _ in plane == 0 ? 235 : 128 }
        let pixel = try render(white, width: 32, height: 16)
        XCTAssertEqual(pixel(7, 8), .zero)
        XCTAssertEqual(pixel(8, 8), SIMD3(repeating: 1023))
        XCTAssertEqual(pixel(23, 8), SIMD3(repeating: 1023))
        XCTAssertEqual(pixel(24, 8), .zero)
    }

    func testNoFrameIsBlack() throws { XCTAssertEqual(try render(nil)(3, 3), .zero) }
}
