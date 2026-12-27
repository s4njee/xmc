import CAudioRing
import Foundation
import QuartzCore

/// Swift owner of the C ring buffer.
final class AudioRing: @unchecked Sendable {
    let raw: OpaquePointer
    let channels: Int
    let sampleRate: Double

    init?(channels: Int, seconds: Double, sampleRate: Double) {
        guard let ring = xmc_ring_create(Int32(channels), Int32(seconds * sampleRate), sampleRate) else { return nil }
        raw = ring
        self.channels = channels
        self.sampleRate = sampleRate
    }

    deinit { xmc_ring_destroy(raw) }

    var readable: Int { Int(xmc_ring_readable(raw)) }
    var secondsQueued: Double { Double(readable) / sampleRate }
    var isDrained: Bool { xmc_ring_drained(raw) }
    var anchor: XMCAudioAnchor? {
        var a = XMCAudioAnchor()
        return xmc_ring_anchor(raw, &a) ? a : nil
    }
}

/// Maps host time to media time. Audio is the master while it plays; the host clock takes
/// over for files without audio and after the audio track ends.
public final class PlaybackClock: @unchecked Sendable {
    private enum Mode {
        case stopped
        /// `start` is what to report until the first audio reaches the device.
        case audio(AudioRing, start: Double)
        case host(media: Double, host: Double, speed: Double)
        case frozen(media: Double, speed: Double)
    }

    /// The display asks about moments slightly ahead of the audio handed out so far.
    private static let lookAhead = 0.05

    private let lock = NSLock()
    private var mode = Mode.stopped
    private var paused = false
    private var latency = 0.0
    private var delay = 0.0
    /// Device timestamps jitter by a millisecond or so, enough to push a frame to the wrong
    /// refresh. This follows media-minus-host time smoothly instead.
    private var smoothed: (host: Double, offset: Double)?

    public init() {}

    /// Media seconds per real second right now; 0 while paused or waiting.
    public var rate: Double {
        lock.withLock {
            guard !paused else { return 0 }
            switch mode {
            case .audio(let ring, _): return ring.anchor?.speed ?? 0
            case .host(_, _, let speed): return speed
            default: return 0
            }
        }
    }

    /// Device latency added to audio host times.
    func setLatency(_ seconds: Double) { lock.withLock { latency = seconds } }
    /// User adjustment: positive plays the sound later relative to the picture.
    func setAudioDelay(_ seconds: Double) { lock.withLock { delay = seconds } }

    func start(audio ring: AudioRing, at media: Double) {
        lock.withLock { mode = .audio(ring, start: media); paused = false; smoothed = nil }
    }

    func start(at media: Double, speed: Double = 1, host: Double = CACurrentMediaTime()) {
        lock.withLock { mode = .host(media: media, host: host, speed: speed); paused = false }
    }

    /// Stand still at a position until the next `start`.
    func hold(at media: Double) { lock.withLock { mode = .frozen(media: media, speed: 1); paused = true } }

    /// Media time that is (or will be) current at a host time. -infinity until playback starts.
    public func time(atHost host: Double = CACurrentMediaTime()) -> Double {
        lock.withLock { locked(host) }
    }

    private func locked(_ host: Double) -> Double {
        switch mode {
        case .stopped: return -.infinity
        case .frozen(let media, _): return media
        case .host(let media, let start, let speed): return media + (host - start) * speed
        case .audio(let ring, let first):
            guard let a = ring.anchor else { return first }
            let start = a.host_time + latency
            let end = a.media_time + a.duration * a.speed
            let offset = a.media_time - start * a.speed
            if let old = smoothed, abs(offset - old.offset) < 0.015 {
                if old.host != a.host_time { smoothed = (a.host_time, old.offset + 0.03 * (offset - old.offset)) }
            } else {
                smoothed = (a.host_time, offset) // first audio, or a real jump such as a new device
            }
            let t = smoothed!.offset + host * a.speed
            // While audio is expected, never run far past what was actually handed to the device.
            if paused { return min(t, end) + delay }
            if t <= end || !ring.isDrained { return min(t, end + Self.lookAhead * a.speed) + delay }
            mode = .host(media: end + delay, host: start + a.duration, speed: a.speed)
            return t + delay
        }
    }

    func pause(host: Double = CACurrentMediaTime()) {
        lock.withLock {
            guard !paused else { return }
            // Audio already handed to the device still plays out, so audio mode freezes itself
            // at the end of the last anchor.
            if case .host(_, _, let speed) = mode { mode = .frozen(media: locked(host), speed: speed) }
            paused = true
        }
    }

    func resume(host: Double = CACurrentMediaTime()) {
        lock.withLock {
            guard paused else { return }
            switch mode {
            case .frozen(let media, let speed): mode = .host(media: media, host: host, speed: speed)
            case .audio(let ring, _):
                if ring.isDrained, let a = ring.anchor { mode = .host(media: locked(host), host: host, speed: a.speed) }
            default: break
            }
            paused = false
            smoothed = nil
        }
    }
}
