import CFFmpeg
import CoreVideo

/// Colour description of a frame, independent of FFmpeg's enums.
public struct ColorInfo: Equatable, Sendable, Codable {
    public enum Matrix: Int, Sendable, Codable { case bt601, bt709, bt2020, smpte240m, fcc }
    public enum Primaries: Int, Sendable, Codable { case bt709, bt601, bt2020, p3 }
    public enum Transfer: Int, Sendable, Codable { case sdr, pq, hlg }

    public var matrix: Matrix
    public var primaries: Primaries
    public var transfer: Transfer
    public var fullRange: Bool
    public var bitDepth: Int
    public var isRGB: Bool
    /// log2 chroma subsampling.
    public var chromaShiftX: Int
    public var chromaShiftY: Int
    /// Chroma sample position inside its luma block: 0 = co-sited with the first luma sample, 0.5 = centred.
    public var chromaSiteX: Double
    public var chromaSiteY: Double

    public init(matrix: Matrix = .bt709, primaries: Primaries = .bt709, transfer: Transfer = .sdr,
                fullRange: Bool = false, bitDepth: Int = 8, isRGB: Bool = false,
                chromaShiftX: Int = 1, chromaShiftY: Int = 1,
                chromaSiteX: Double = 0, chromaSiteY: Double = 0.5) {
        self.matrix = matrix
        self.primaries = primaries
        self.transfer = transfer
        self.fullRange = fullRange
        self.bitDepth = bitDepth
        self.isRGB = isRGB
        self.chromaShiftX = chromaShiftX
        self.chromaShiftY = chromaShiftY
        self.chromaSiteX = chromaSiteX
        self.chromaSiteY = chromaSiteY
    }
}

public struct VideoFrame: @unchecked Sendable {
    /// IOSurface-backed, so either presentation path can use it without a copy.
    public let pixelBuffer: CVPixelBuffer
    /// Seconds from the start of the file.
    public let pts: Double
    public let duration: Double
    public let color: ColorInfo
    /// Width divided by height of one pixel.
    public let pixelAspect: Double
    /// Decoded by the media engine rather than the CPU.
    public let isHardware: Bool
    /// Clockwise turn needed for display: 0, 90, 180 or 270. Applied after mirroring.
    public let rotation: Int
    public let isMirrored: Bool
    /// Brightest level of an HDR picture in nits, for tone mapping.
    public let peak: Double
    /// Set when the picture can only be shown correctly by applying this.
    public let dolbyVision: XMCDolbyVision?

    public init(pixelBuffer: CVPixelBuffer, pts: Double, duration: Double, color: ColorInfo, pixelAspect: Double = 1,
                isHardware: Bool = false, rotation: Int = 0, isMirrored: Bool = false,
                peak: Double = 1000, dolbyVision: XMCDolbyVision? = nil) {
        self.pixelBuffer = pixelBuffer
        self.pts = pts
        self.duration = duration
        self.color = color
        self.pixelAspect = pixelAspect
        self.isHardware = isHardware
        self.rotation = rotation
        self.isMirrored = isMirrored
        self.peak = peak
        self.dolbyVision = dolbyVision
    }

    public var width: Int { CVPixelBufferGetWidth(pixelBuffer) }
    public var height: Int { CVPixelBufferGetHeight(pixelBuffer) }
    /// Size as displayed, with square pixels and after rotation.
    public var displaySize: (width: Double, height: Double) {
        let w = Double(width) * pixelAspect, h = Double(height)
        return rotation == 90 || rotation == 270 ? (h, w) : (w, h)
    }
}
