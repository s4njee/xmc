import CFFmpeg
import CoreVideo
import Foundation
import IOSurface

// What the app and the sandboxed service say to each other. The service handles files from
// strangers, so the app checks everything that comes back.

/// Implemented by the service. One connection plays one file, or makes previews of one.
@objc protocol DecodingService {
    /// Answers when the connection closes. macOS runs a service in the background, at a crawl,
    /// unless the app is waiting for an answer, so the app always waits for this one.
    func stayAwake(reply: @escaping () -> Void)

    /// `files` are for reading only: one for playback and one for `EarlierSubtitles`. Empty for a server.
    func open(_ request: Data, files: [FileHandle], reply: @escaping (_ opened: Data?, _ problem: String?) -> Void)
    func restart(_ request: Data)
    func cancel()
    func close(reply: @escaping () -> Void)

    /// -1 turns them off.
    func selectSubtitle(_ track: Int32)
    func setSubtitleStyle(_ style: Data)
    /// A subtitle file, and any file that belongs to it. Answers with all tracks.
    func loadSubtitles(names: [String], contents: [Data], language: String?, reply: @escaping (_ tracks: Data?, _ problem: String?) -> Void)
    /// `known` are pictures the app still has. The answer is 0 for no picture, and comes without
    /// content when the app has it already.
    func subtitle(at time: Double, geometry: Data, known: [Int], reply: @escaping (_ id: Int, _ shape: Data?, _ pixels: Data?) -> Void)

    func openPreviews(_ url: URL, file: FileHandle)
    func preview(near time: Double, reply: @escaping (IOSurface?, Data?) -> Void)
}

/// Implemented by the app.
@objc protocol DecodingClient {
    /// Answers once there is room for more. False: not wanted any more.
    func video(_ surface: IOSurface, _ description: Data, reply: @escaping (Bool) -> Void)
    func audio(_ samples: Data, count: Int, generation: Int, reply: @escaping (Bool) -> Void)
    func event(_ event: Data)
}

enum PipelineEvent: Codable {
    case videoEnded(generation: Int, problem: String?)
    case needsEarlierStart(generation: Int)
    case audioRestarted(Restart, silent: Bool)
    case audioEnded(generation: Int)
    case subtitlesChanged
    case status(PipelineStatus)
}

struct OpenRequest: Codable {
    var url: URL
    var options: PipelineOptions
}

struct OpenReply: Codable {
    var info: MediaInfo
    var hasVideo: Bool
    var audioStream: Int32
    var tracks: [SubtitleTrack]
}

struct SubtitleShape: Codable {
    var width, height: Int
    var x, y, displayWidth, displayHeight: Double
}

/// A `VideoFrame` without its picture.
struct FrameDescription: Codable {
    var pts, duration, decodeSeconds: Double
    var generation: Int
    var width, height: Int
    var color: ColorInfo
    var pixelAspect: Double
    var isHardware: Bool
    var rotation: Int
    var isMirrored: Bool
    var peak: Double
    var dolbyVision: Data?
    /// What the media engine says about the picture, for the system's video layer.
    var attachments: Data?

    init(_ frame: VideoFrame, decodeSeconds: Double = 0, generation: Int = 0) {
        (pts, duration, self.decodeSeconds, self.generation) = (frame.pts, frame.duration, decodeSeconds, generation)
        (width, height, color, pixelAspect) = (frame.width, frame.height, frame.color, frame.pixelAspect)
        (isHardware, rotation, isMirrored, peak) = (frame.isHardware, frame.rotation, frame.isMirrored, frame.peak)
        dolbyVision = frame.dolbyVision.map { withUnsafeBytes(of: $0) { Data($0) } }
        if frame.isHardware, let all = CVBufferCopyAttachments(frame.pixelBuffer, .shouldPropagate) as? [String: Any] {
            let plain = all.filter { $0.value is String || $0.value is Data || $0.value is NSNumber }
            attachments = plain.isEmpty ? nil : try? PropertyListSerialization.data(fromPropertyList: plain, format: .binary, options: 0)
        }
    }

    private static let formats: Set<OSType> = [
        kCVPixelFormatType_32BGRA,
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_422YpCbCr8BiPlanarFullRange, kCVPixelFormatType_444YpCbCr8BiPlanarFullRange,
        kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr10BiPlanarFullRange, kCVPixelFormatType_422YpCbCr10BiPlanarFullRange, kCVPixelFormatType_444YpCbCr10BiPlanarFullRange,
    ]

    /// Nil when it does not add up.
    func frame(_ surface: IOSurface) -> VideoFrame? {
        guard [pts, duration, decodeSeconds, peak, pixelAspect].allSatisfy(\.isFinite), duration >= 0, pixelAspect > 0.01, pixelAspect < 100,
              peak > 0, [0, 90, 180, 270].contains(rotation), (8...16).contains(color.bitDepth), (0...1).contains(color.chromaShiftX), (0...1).contains(color.chromaShiftY),
              Self.formats.contains(surface.pixelFormat) else { return nil }
        let raw = unsafeBitCast(surface, to: IOSurfaceRef.self) // the same object under its C name
        var made: Unmanaged<CVPixelBuffer>?
        guard CVPixelBufferCreateWithIOSurface(nil, raw, nil, &made) == kCVReturnSuccess, let buffer = made?.takeRetainedValue() else { return nil }
        let isRGB = CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA
        guard isRGB == color.isRGB, CVPixelBufferGetPlaneCount(buffer) == (isRGB ? 0 : 2), CVPixelBufferGetWidth(buffer) == width, CVPixelBufferGetHeight(buffer) == height else { return nil }
        if let attachments, let all = try? PropertyListSerialization.propertyList(from: attachments, format: nil) as? [String: Any] {
            for (key, value) in all { CVBufferSetAttachment(buffer, key as CFString, value as CFTypeRef, .shouldPropagate) }
        }
        var vision: XMCDolbyVision?
        if let dolbyVision {
            guard dolbyVision.count == MemoryLayout<XMCDolbyVision>.size else { return nil }
            var value = XMCDolbyVision()
            withUnsafeMutableBytes(of: &value) { _ = dolbyVision.copyBytes(to: $0) }
            vision = value.checked
            if vision == nil { return nil }
        }
        return VideoFrame(pixelBuffer: buffer, pts: pts, duration: duration, color: color, pixelAspect: pixelAspect, isHardware: isHardware,
                          rotation: rotation, isMirrored: isMirrored, peak: peak, dolbyVision: vision)
    }
}

private extension XMCDolbyVision {
    /// The shader uses these counts to index its tables.
    var checked: XMCDolbyVision? {
        let counts = [pieces.0, pieces.1, pieces.2]
        var orders = mmr_order
        let valid = withUnsafeBytes(of: &orders) { $0.bindMemory(to: Int32.self).allSatisfy { (0...3).contains($0) } }
        return counts.allSatisfy { (0...8).contains($0) } && valid ? self : nil
    }
}

enum Wire {
    static func encode<T: Encodable>(_ value: T) -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return (try? encoder.encode([value])) ?? Data()
    }
    static func decode<T: Decodable>(_: T.Type, _ data: Data?) -> T? {
        data.flatMap { try? PropertyListDecoder().decode([T].self, from: $0) }?.first
    }

    static var service: NSXPCInterface {
        let interface = NSXPCInterface(with: DecodingService.self)
        func allow(_ classes: [AnyClass], _ selector: Selector, _ argument: Int) {
            interface.setClasses(NSSet(array: classes) as! Set<AnyHashable>, for: selector, argumentIndex: argument, ofReply: false)
        }
        allow([NSArray.self, FileHandle.self], #selector(DecodingService.open(_:files:reply:)), 1)
        let load = #selector(DecodingService.loadSubtitles(names:contents:language:reply:))
        allow([NSArray.self, NSString.self], load, 0)
        allow([NSArray.self, NSData.self], load, 1)
        allow([NSArray.self, NSNumber.self], #selector(DecodingService.subtitle(at:geometry:known:reply:)), 2)
        return interface
    }
    static var client: NSXPCInterface { NSXPCInterface(with: DecodingClient.self) }
}
