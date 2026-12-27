import CoreGraphics
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers
import XMCCore

extension ColorInfo {
    /// What the renderer's output values mean.
    var colorSpace: CGColorSpace? {
        let name: CFString
        switch (transfer, primaries) {
        case (.pq, _): name = CGColorSpace.itur_2100_PQ
        case (.hlg, _): name = CGColorSpace.itur_2100_HLG
        case (.sdr, .bt2020): name = CGColorSpace.itur_2020
        case (.sdr, .p3): name = CGColorSpace.displayP3
        case (.sdr, _): name = isRGB ? CGColorSpace.sRGB : CGColorSpace.itur_709
        }
        return CGColorSpace(name: name)
    }
}

extension VideoRenderer {
    /// The frame as displayed (rotated, square pixels), at its own size or no larger than
    /// `maxSize`. 16 bits per channel, tagged with the video's colour space. Blocks for the GPU.
    /// `toneMapped` turns HDR into SDR, for small previews.
    public func image(of frame: VideoFrame, maxSize: CGSize? = nil, toneMapped: Bool = false) -> CGImage? {
        let linear = toneMapped && frame.color.transfer != .sdr
        imageLock.lock()
        defer { imageLock.unlock() }
        let size = frame.displaySize
        let scale = maxSize.map { min(1, $0.width / size.width, $0.height / size.height) } ?? 1
        let width = max(1, Int((size.width * scale).rounded())), height = max(1, Int((size.height * scale).rounded()))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: linear ? Self.linearFormat : Self.outputFormat, width: width, height: height, mipmapped: false)
        descriptor.usage = [.renderTarget]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor), let commands = encode(frame, into: texture) else { return nil }
        commands.commit()
        commands.waitUntilCompleted()

        if linear {
            var data = Data(count: width * height * 8)
            data.withUnsafeMutableBytes { texture.getBytes($0.baseAddress!, bytesPerRow: width * 8, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0) }
            guard let provider = CGDataProvider(data: data as CFData), let space = CGColorSpace(name: CGColorSpace.linearITUR_2020) else { return nil }
            return CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: width * 8, space: space,
                           bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue),
                           provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        }
        var packed = [UInt32](repeating: 0, count: width * height)
        texture.getBytes(&packed, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        var samples = [UInt16](repeating: 0, count: width * height * 3)
        for (i, pixel) in packed.enumerated() {
            func wide(_ v: UInt32) -> UInt16 { UInt16(v << 6 | v >> 4) } // 10 to 16 bits
            samples[i * 3] = wide(pixel >> 20 & 1023)
            samples[i * 3 + 1] = wide(pixel >> 10 & 1023)
            samples[i * 3 + 2] = wide(pixel & 1023)
        }
        let data = samples.withUnsafeBytes { Data($0) }
        guard let provider = CGDataProvider(data: data as CFData), let space = frame.color.colorSpace else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 48, bytesPerRow: width * 6, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue | CGBitmapInfo.byteOrder16Little.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// 16-bit PNG with the colour profile embedded.
    public static func writePNG(_ image: CGImage, to url: URL) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw RenderError(message: "Could not create \(url.lastPathComponent)")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw RenderError(message: "Could not write \(url.lastPathComponent)") }
    }
}
