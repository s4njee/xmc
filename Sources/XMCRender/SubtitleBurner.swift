import CoreGraphics
import CoreVideo
import Foundation
import simd
import XMCCore

/// Puts subtitles into the picture itself. The Picture in Picture window shows only the frames
/// of the video layer, so nothing can lie on top there.
///
/// The frame is copied and the subtitle blended into its luma and chroma, so that all other
/// pixels keep their exact values. Blending matches `overlay_fragment` in the shaders.
final class SubtitleBurner {
    /// A subtitle in the units of one kind of frame. Values are multiplied by their coverage.
    private struct Layer {
        var x = 0, y = 0, width = 0, height = 0, channels = 1
        var values: [Float] = [], cover: [Float] = []
    }
    private var pool: CVPixelBufferPool?
    private var shape: [Int] = []
    private var ready: (image: SubtitleImage, color: ColorInfo, shape: [Int], aspect: Double, layers: [Layer])?

    /// Where subtitles go in a picture that is all there is to see. In square pixels.
    static func geometry(_ frame: VideoFrame) -> SubtitleGeometry {
        let width = Int((Double(frame.width) * frame.pixelAspect).rounded())
        return SubtitleGeometry(viewWidth: width, viewHeight: frame.height, videoX: 0, videoY: 0, videoWidth: width,
                                videoHeight: frame.height, sourceWidth: frame.width, sourceHeight: frame.height)
    }

    /// A copy of the picture with the subtitle in it; the original may still be in use elsewhere.
    /// Nil for layouts that no decoder here produces.
    func burn(_ image: SubtitleImage, into frame: VideoFrame) -> CVPixelBuffer? {
        let source = frame.pixelBuffer
        guard CVPixelBufferGetPlaneCount(source) == 2, !frame.color.isRGB, let target = copy(source) else { return nil }
        if ready?.image !== image || ready?.color != frame.color || ready?.shape != shape || ready?.aspect != frame.pixelAspect {
            ready = (image, frame.color, shape, frame.pixelAspect, layers(image, frame))
        }
        CVPixelBufferLockBaseAddress(target, [])
        defer { CVPixelBufferUnlockBaseAddress(target, []) }
        for (plane, layer) in (ready?.layers ?? []).enumerated() {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(target, plane) else { return nil }
            let stride = CVPixelBufferGetBytesPerRowOfPlane(target, plane)
            if frame.color.bitDepth > 8 {
                blend(layer, base, stride, UInt16.self, unit: Float(1 << (16 - frame.color.bitDepth)))
            } else {
                blend(layer, base, stride, UInt8.self, unit: 1)
            }
        }
        return target
    }

    private func blend<T: FixedWidthInteger & UnsignedInteger>(_ layer: Layer, _ base: UnsafeMutableRawPointer, _ stride: Int, _: T.Type, unit: Float) {
        layer.values.withUnsafeBufferPointer { values in
            layer.cover.withUnsafeBufferPointer { cover in
                for row in 0..<layer.height {
                    let line = (base + (layer.y + row) * stride).assumingMemoryBound(to: T.self) + layer.x * layer.channels
                    for column in 0..<layer.width {
                        let at = row * layer.width + column, a = cover[at]
                        guard a > 0 else { continue }
                        for c in 0..<layer.channels {
                            let i = column * layer.channels + c
                            let mixed = Float(line[i]) * (1 - a) + values[at * layer.channels + c] * unit
                            line[i] = T(min(max(mixed.rounded(), 0), Float(T.max)))
                        }
                    }
                }
            }
        }
    }

    /// The subtitle at the size of the frame's own pixels, as luma and as chroma.
    private func layers(_ image: SubtitleImage, _ frame: VideoFrame) -> [Layer] {
        let color = frame.color, across = Double(frame.width) / Double(Self.geometry(frame).viewWidth)
        let place = CGRect(x: image.x * across, y: image.y, width: image.displayWidth * across, height: image.displayHeight)
        // Whole chroma samples.
        let sx = color.chromaShiftX, sy = color.chromaShiftY
        func whole(_ v: Int, _ shift: Int) -> Int { v & ~((1 << shift) - 1) }
        let x0 = whole(max(0, Int(place.minX.rounded(.down))), sx), y0 = whole(max(0, Int(place.minY.rounded(.down))), sy)
        let right = min(whole(Int(place.maxX.rounded(.up)) + sx, sx), whole(frame.width, sx))
        let bottom = min(whole(Int(place.maxY.rounded(.up)) + sy, sy), whole(frame.height, sy))
        let width = right - x0, height = bottom - y0
        guard width > 0, height > 0, let pixels = Self.resample(image, to: place.offsetBy(dx: Double(-x0), dy: Double(-y0)), width, height) else { return [] }

        let (kr, kb) = ColorConversion.lumaWeights(color.matrix)
        let weights = SIMD3(Float(kr), Float(1 - kr - kb), Float(kb)), unit = Float(1 << (color.bitDepth - 8)), top = Float(1 << color.bitDepth) - 1
        let (lumaScale, lumaZero) = color.fullRange ? (top, 0) : (219 * unit, 16 * unit)
        let chromaScale = color.fullRange ? top : 224 * unit
        var luma = Layer(x: x0, y: y0, width: width, height: height, channels: 1)
        luma.values = .init(repeating: 0, count: width * height)
        luma.cover = luma.values
        var chroma = Layer(x: x0 >> sx, y: y0 >> sy, width: width >> sx, height: height >> sy, channels: 2)
        chroma.cover = .init(repeating: 0, count: chroma.width * chroma.height)
        chroma.values = .init(repeating: 0, count: chroma.width * chroma.height * 2)
        let share = 1 / Float(1 << (sx + sy)), zero = 128 * unit
        let blueScale = chromaScale / (2 * (1 - Float(kb))), redScale = chromaScale / (2 * (1 - Float(kr)))
        var last: (key: UInt32, rgb: SIMD3<Float>) = (0, .zero) // most of a subtitle is one colour
        for y in 0..<height {
            for x in 0..<width {
                let at = y * width + x, p = pixels[at]
                guard p >> 24 != 0 else { continue }
                let a = Float(p >> 24) / 255
                if p != last.key {
                    let parts = SIMD3<Float>(Float(p >> 16 & 255), Float(p >> 8 & 255), Float(p & 255))
                    let rgb: SIMD3<Float> = simd_min(parts / (255 * a), SIMD3<Float>(repeating: 1))
                    last = (p, Self.encoded(rgb, color.transfer))
                }
                let l = simd_dot(last.rgb, weights)
                luma.cover[at] = a
                luma.values[at] = (l * lumaScale + lumaZero) * a
                let c = (y >> sy) * chroma.width + x >> sx
                let part = a * share
                chroma.cover[c] += part
                chroma.values[c * 2] += ((last.rgb.z - l) * blueScale + zero) * part
                chroma.values[c * 2 + 1] += ((last.rgb.x - l) * redScale + zero) * part
            }
        }
        return [luma, chroma]
    }

    /// sRGB as the video encodes it. On HDR video white is at 203 nits.
    private static func encoded(_ rgb: SIMD3<Float>, _ transfer: ColorInfo.Transfer) -> SIMD3<Float> {
        guard transfer != .sdr else { return rgb }
        func map(_ v: SIMD3<Float>, _ f: (Float) -> Float) -> SIMD3<Float> { SIMD3(f(v.x), f(v.y), f(v.z)) }
        let linear = map(rgb) { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
        let to2020 = simd_float3x3(columns: (SIMD3(0.6274, 0.0691, 0.0164), SIMD3(0.3293, 0.9195, 0.0880), SIMD3(0.0433, 0.0114, 0.8956)))
        let wide = simd_clamp(to2020 * linear, SIMD3(repeating: 0), SIMD3(repeating: 1))
        if transfer == .hlg {
            return map(wide * 0.26496) { $0 <= 1.0 / 12 ? sqrt(3 * $0) : 0.17883277 * log(12 * $0 - 0.28466892) + 0.55991073 }
        }
        return map(wide * 203 / 10_000) {
            let p = pow($0, 0.1593017578125)
            return pow((0.8359375 + 18.8515625 * p) / (1 + 18.6875 * p), 78.84375)
        }
    }

    /// Premultiplied 0xAARRGGBB. `place` counts from the top.
    private static func resample(_ image: SubtitleImage, to place: CGRect, _ width: Int, _ height: Int) -> [UInt32]? {
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let provider = CGDataProvider(data: Data(image.pixels) as CFData),
              let picture = CGImage(width: image.width, height: image.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: image.width * 4, space: space,
                                    bitmapInfo: CGBitmapInfo(rawValue: info), provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return nil }
        var pixels = [UInt32](repeating: 0, count: width * height)
        let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space, bitmapInfo: info) else { return false }
            context.interpolationQuality = .high
            context.draw(picture, in: CGRect(x: place.minX, y: Double(height) - place.maxY, width: place.width, height: place.height))
            return true
        }
        return drawn ? pixels : nil
    }

    private func copy(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        let now = [CVPixelBufferGetWidth(source), CVPixelBufferGetHeight(source), Int(CVPixelBufferGetPixelFormatType(source))]
        if now != shape {
            let attributes = [kCVPixelBufferWidthKey: now[0], kCVPixelBufferHeightKey: now[1], kCVPixelBufferPixelFormatTypeKey: now[2],
                              kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary, kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
            pool = nil
            CVPixelBufferPoolCreate(nil, nil, attributes, &pool)
            shape = now
        }
        var made: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made) == kCVReturnSuccess, let target = made else { return nil }
        CVPixelBufferLockBaseAddress(source, .readOnly)
        CVPixelBufferLockBaseAddress(target, [])
        defer {
            CVPixelBufferUnlockBaseAddress(target, [])
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
        }
        for plane in 0..<CVPixelBufferGetPlaneCount(source) {
            guard let from = CVPixelBufferGetBaseAddressOfPlane(source, plane), let to = CVPixelBufferGetBaseAddressOfPlane(target, plane) else { return nil }
            let a = CVPixelBufferGetBytesPerRowOfPlane(source, plane), b = CVPixelBufferGetBytesPerRowOfPlane(target, plane), rows = CVPixelBufferGetHeightOfPlane(source, plane)
            if a == b { memcpy(to, from, a * rows) } else { for row in 0..<rows { memcpy(to + row * b, from + row * a, min(a, b)) } }
        }
        CVBufferPropagateAttachments(source, target)
        return target
    }
}
