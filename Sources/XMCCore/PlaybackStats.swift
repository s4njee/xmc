import Foundation

/// Counters gathered while playing; feeds the overlay and the JSON measurement report.
public final class PlaybackStats: @unchecked Sendable {
    public struct Presentation: Sendable {
        public let pts: Double
        /// Host time the frame actually reached the display.
        public let host: Double
        /// Presented time minus due time, seconds. Positive means late.
        public let error: Double
        /// Host time of the refresh the frame was meant for.
        public let target: Double

        public init(pts: Double, host: Double, error: Double, target: Double) {
            self.pts = pts
            self.host = host
            self.target = target
            self.error = error
        }
    }

    private let lock = NSLock()
    private var decode: [Double] = []
    private var render: [Double] = []
    private var shown: [Presentation] = []
    private var droppedCount = 0
    private var hardwareActive = false
    private var refreshInterval = 1.0 / 60
    private let limit = 200_000

    public init() {}

    func addDecode(_ seconds: Double, hardware: Bool) {
        lock.withLock {
            hardwareActive = hardware
            if decode.count < limit { decode.append(seconds) }
        }
    }
    /// Whether the latest frame came from the media engine.
    public var isHardware: Bool { lock.withLock { hardwareActive } }
    public func addRender(_ seconds: Double) { lock.withLock { if render.count < limit { render.append(seconds) } } }
    public func addDropped(_ n: Int) { lock.withLock { droppedCount += n } }
    public func addPresentation(_ p: Presentation) { lock.withLock { if shown.count < limit { shown.append(p) } } }

    /// Seconds between display refreshes.
    public var refresh: Double {
        get { lock.withLock { refreshInterval } }
        set { lock.withLock { refreshInterval = newValue } }
    }

    /// Share of frames shown for a number of refreshes that perfect pacing would never use.
    /// 24 fps at 165 Hz needs 6.875 refreshes a frame, so 6 and 7 are right and 5 or 8 is judder.
    public var judder: Double { unevenness(\.host) }
    /// The same for the refreshes that frames were meant for. What `judder` has on top of this
    /// comes from frames that reached the screen later than asked.
    public var plannedJudder: Double { unevenness(\.target) }

    private func unevenness(_ time: KeyPath<Presentation, Double>) -> Double {
        let (shown, refresh): ([Presentation], Double) = lock.withLock { (self.shown, self.refreshInterval) }
        guard shown.count > 2 else { return 0 }
        var bad = 0
        for (next, this) in zip(shown.dropFirst(), shown) {
            let ideal = (next.pts - this.pts) / refresh, actual = ((next[keyPath: time] - this[keyPath: time]) / refresh).rounded()
            if actual < (ideal - 0.02).rounded(.down) || actual > (ideal + 0.02).rounded(.up) { bad += 1 }
        }
        return Double(bad) / Double(shown.count - 1)
    }

    public var dropped: Int { lock.withLock { droppedCount } }
    public var presentations: [Presentation] { lock.withLock { shown } }
    public var decodeTimes: [Double] { lock.withLock { decode } }
    public var renderTimes: [Double] { lock.withLock { render } }

    /// Averages over the most recent samples, for the overlay.
    public func recent(_ n: Int = 60) -> (decode: Double, render: Double, error: Double) {
        func mean(_ v: some Collection<Double>) -> Double { v.isEmpty ? 0 : v.reduce(0, +) / Double(v.count) }
        return lock.withLock { (mean(decode.suffix(n)), mean(render.suffix(n)), mean(shown.suffix(n).map(\.error))) }
    }
}
