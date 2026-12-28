import AVFoundation
import CoreVideo
import QuartzCore
import XMCCore

/// The low-power path: hands decoded frames to the system's own video layer, which can scale and
/// convert them without the GPU. Subtitles go into a separate layer on top, or into the frames
/// themselves for Picture in Picture.
///
/// Frames stay in the player's queue until they are due, so stepping and seeking work the same
/// way as on the Metal path; the layer just gets them early.
final class DirectPresenter: @unchecked Sendable {
    let layer = AVSampleBufferDisplayLayer()
    let subtitleLayer = CALayer()

    private let queue = DispatchQueue(label: "xmc.direct", qos: .userInteractive)
    private let timebase: CMTimebase
    // Below: only on `queue`.
    private var player: Player?
    private var timer: DispatchSourceTimer?
    private var generation = -1
    private var enqueuedUpTo = -Double.infinity
    private var format: CMVideoFormatDescription?
    private var rate = 0.0
    private var geometry: ((VideoFrame) -> SubtitleGeometry?)?
    private var subtitle: SubtitleImage?
    private var scale = 2.0
    private var burner: SubtitleBurner?
    private var burnt: (pts: Double, image: SubtitleImage?)? // what the picture on screen has in it, while paused

    private let lock = NSLock()
    private var shown: VideoFrame?
    private var count = 0, worst = 0.0, burntCount = 0
    var currentFrame: VideoFrame? { lock.withLock { shown } }
    /// Frames handed over, and how far the layer's clock was off at worst.
    var statistics: (frames: Int, worstClockError: Double) { lock.withLock { (count, worst) } }

    /// Frames that were given a subtitle of their own.
    var burntFrames: Int { lock.withLock { burntCount } }

    init() {
        var made: CMTimebase?
        CMTimebaseCreateWithSourceClock(allocator: nil, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &made)
        timebase = made! // only fails when out of memory
        CMTimebaseSetRate(timebase, rate: 0)
        layer.controlTimebase = timebase
        layer.videoGravity = .resizeAspect
        layer.isOpaque = false
        subtitleLayer.isGeometryFlipped = false
        subtitleLayer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
    }

    /// What this path can show without our own processing.
    static func supports(_ frame: VideoFrame) -> Bool {
        frame.rotation == 0 && !frame.isMirrored && frame.dolbyVision == nil && !frame.color.isRGB
    }

    /// `current` is the picture on screen now, which has already left the player's queue.
    func start(_ player: Player, current: VideoFrame?) {
        lock.withLock { shown = current }
        queue.async { [self] in
            self.player = player
            (generation, enqueuedUpTo) = (player.frames.currentGeneration, -.infinity)
            layer.flush()
            if let current, let sample = sample(current, player) {
                layer.enqueue(sample)
                enqueuedUpTo = current.pts
            }
            guard timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            // The queue holds eight frames: 66 ms even at 120 fps.
            timer.schedule(deadline: .now(), repeating: .milliseconds(30), leeway: .milliseconds(5))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        }
    }

    /// Returns the picture on screen, once nothing more will be taken from the player.
    func stop() -> VideoFrame? {
        queue.sync {
            timer?.cancel()
            timer = nil
            player = nil
            geometry = nil
            subtitle = nil
            burner = nil
            burnt = nil
            CMTimebaseSetRate(timebase, rate: 0)
            rate = 0
            return lock.withLock { let last = shown; shown = nil; return last }
        }
    }

    /// Something changed while paused.
    func redraw() { queue.async { [weak self] in self?.tick() } }
    /// Where subtitles go, after the window or the controls have changed.
    func update(scale: Double, geometry: @escaping (VideoFrame) -> SubtitleGeometry?) {
        queue.async { [weak self] in
            guard let self else { return }
            (self.scale, self.geometry) = (scale, geometry)
            tick()
        }
    }

    /// Put subtitles into the frames instead of on top.
    func setBurning(_ on: Bool) {
        queue.async { [weak self] in
            guard let self, on != (burner != nil), player != nil else { return }
            burner = on ? SubtitleBurner() : nil
            subtitle = nil
            burnt = nil
            if on { hideSubtitle() }
            if player?.clock.rate == 0 { showAgain() }
            tick()
        }
    }

    /// Hand the picture on screen over once more, because it should look different now.
    private func showAgain() {
        guard let player, let frame = currentFrame, let sample = sample(frame, player) else { return }
        layer.flush()
        layer.enqueue(sample)
        enqueuedUpTo = frame.pts
    }

    private func tick() {
        guard let player else { return }
        if layer.status == .failed { layer.flush(); (generation, enqueuedUpTo) = (-1, -.infinity) }
        let current = player.frames.currentGeneration
        if current != generation {
            generation = current
            enqueuedUpTo = -.infinity
            layer.flush() // keeps the last picture until the next one arrives
        }
        follow(player.clock)

        // Not asking isReadyForMoreMediaData: that is about memory, and our queue is short already.
        let now = player.clock.time()
        for frame in player.frames.upcoming(after: enqueuedUpTo) {
            guard let sample = sample(frame, player) else { continue }
            layer.enqueue(sample)
            if frame.pts + frame.duration < now { player.stats.addDropped(1) } // too late to be seen
            enqueuedUpTo = frame.pts
            lock.withLock { count += 1 }
        }
        if let due = player.frames.dequeue(at: player.clock.time()) { lock.withLock { shown = due.frame } }
        guard let frame = currentFrame else { return }
        guard burner != nil else { return showSubtitle(frame, player) }
        // While paused, a newly chosen track or style has to reach the picture that is there.
        if player.clock.rate == 0, burnt?.pts != frame.pts || !Self.same(burnt?.image, player.subtitles.image(at: frame.pts, SubtitleBurner.geometry(frame))) {
            showAgain()
            burnt = (frame.pts, player.subtitles.image(at: frame.pts, SubtitleBurner.geometry(frame)))
        }
    }

    private static func same(_ a: SubtitleImage?, _ b: SubtitleImage?) -> Bool {
        a === b || (a != nil && b != nil && a!.x == b!.x && a!.y == b!.y && a!.pixels == b!.pixels)
    }

    /// Keep the layer's clock on the player's, which follows the audio device.
    private func follow(_ clock: PlaybackClock) {
        let host = CACurrentMediaTime()
        var now = clock.time(atHost: host)
        if !now.isFinite { // audio is still starting: show the first picture already
            guard let first = player?.frames.peek() else { return }
            now = first.pts
        }
        let error = CMTimebaseGetTime(timebase).seconds - now, wanted = clock.rate
        if rate == wanted && rate != 0 && abs(error) < 1 { lock.withLock { worst = max(worst, abs(error)) } }
        guard rate != wanted || abs(error) > (wanted == 0 ? 0.0001 : 0.003) else { return }
        rate = wanted
        CMTimebaseSetRateAndAnchorTime(timebase, rate: wanted, anchorTime: CMTime(seconds: now, preferredTimescale: 1_000_000),
                                       immediateSourceTime: CMTime(seconds: host, preferredTimescale: 1_000_000_000))
    }

    private func sample(_ frame: VideoFrame, _ player: Player) -> CMSampleBuffer? {
        var buffer = frame.pixelBuffer
        Self.tag(buffer, frame)
        if let burner, let image = player.subtitles.image(at: frame.pts, SubtitleBurner.geometry(frame)), let copy = burner.burn(image, into: frame) {
            buffer = copy
            lock.withLock { burntCount += 1 }
        }
        if format == nil || !CMVideoFormatDescriptionMatchesImageBuffer(format!, imageBuffer: buffer) {
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format)
        }
        guard let format else { return nil }
        var timing = CMSampleTimingInfo(duration: CMTime(seconds: frame.duration, preferredTimescale: 1_000_000),
                                        presentationTimeStamp: CMTime(seconds: frame.pts, preferredTimescale: 1_000_000), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer, formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample)
        return sample
    }

    /// The system reads colours and shape from attachments; software-decoded frames have none.
    static func tag(_ buffer: CVPixelBuffer, _ frame: VideoFrame) {
        func set(_ key: CFString, _ value: CFTypeRef) { CVBufferSetAttachment(buffer, key, value, .shouldPropagate) }
        let color = frame.color
        switch color.matrix {
        case .bt601, .fcc: set(kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_601_4)
        case .bt709: set(kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        case .bt2020: set(kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020)
        case .smpte240m: set(kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_SMPTE_240M_1995)
        }
        switch color.primaries {
        case .bt601: set(kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_SMPTE_C)
        case .bt709: set(kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2)
        case .bt2020: set(kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020)
        case .p3: set(kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_P3_D65)
        }
        switch color.transfer {
        case .sdr: set(kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2)
        case .pq: set(kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ)
        case .hlg: set(kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_2100_HLG)
        }
        if abs(frame.pixelAspect - 1) > 0.0001 {
            set(kCVImageBufferPixelAspectRatioKey, [kCVImageBufferPixelAspectRatioHorizontalSpacingKey: Int((frame.pixelAspect * 10_000).rounded()),
                                                    kCVImageBufferPixelAspectRatioVerticalSpacingKey: 10_000] as CFDictionary)
        }
    }

    private func hideSubtitle() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        subtitleLayer.isHidden = true
        CATransaction.commit()
        CATransaction.flush()
    }

    private func showSubtitle(_ frame: VideoFrame, _ player: Player) {
        guard let geometry = geometry?(frame) else { return }
        let image = player.subtitles.image(at: frame.pts, geometry)
        guard image !== subtitle else { return }
        subtitle = image
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        subtitleLayer.isHidden = image == nil
        if let image, let provider = CGDataProvider(data: Data(image.pixels) as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB) {
            subtitleLayer.contents = CGImage(
                width: image.width, height: image.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: image.width * 4, space: space,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
            // Core Animation counts from the bottom.
            subtitleLayer.frame = CGRect(x: image.x / scale, y: (Double(geometry.viewHeight) - image.y - image.displayHeight) / scale,
                                         width: image.displayWidth / scale, height: image.displayHeight / scale)
        }
        CATransaction.commit()
        CATransaction.flush() // this thread has no run loop to do it
    }
}
