import Foundation

/// Bounded queue of decoded frames between the decode thread and the renderer.
public final class FrameQueue: @unchecked Sendable {
    enum PushResult { case pushed, stale, aborted }

    private let capacity: Int
    private let condition = NSCondition()
    private var frames: [VideoFrame] = []
    private var generation = 0
    private var aborted = false
    private var unseen = 0
    private var shown: Double?

    public init(capacity: Int) { self.capacity = max(2, capacity) }

    public var count: Int { condition.withLock { frames.count } }
    /// Frames thrown away because nobody was displaying them (hidden window).
    public var staleCount: Int { condition.withLock { unseen } }

    /// Blocks while full. `.stale` means a restart has made this frame obsolete.
    ///
    /// A hidden window stops asking for frames. If decoding then stalled, the demuxer would
    /// stall too and audio would starve, so frames well behind the clock are discarded here.
    func push(_ frame: VideoFrame, generation: Int, now: () -> Double) -> PushResult {
        condition.lock()
        defer { condition.unlock() }
        while frames.count >= capacity && !aborted && generation == self.generation {
            if frames[1].pts < now() - 0.25 {
                frames.removeFirst()
                unseen += 1
            } else {
                condition.wait(until: Date(timeIntervalSinceNow: 0.05))
            }
        }
        if aborted { return .aborted }
        if generation != self.generation { return .stale }
        frames.append(frame)
        return .pushed
    }

    /// The newest frame due at `time`, plus how many older ones it replaced.
    public func dequeue(at time: Double) -> (frame: VideoFrame, dropped: Int)? {
        condition.lock()
        defer { condition.unlock() }
        guard let due = frames.lastIndex(where: { $0.pts <= time }) else { return nil }
        let frame = frames[due]
        frames.removeFirst(due + 1)
        shown = frame.pts
        condition.broadcast()
        return (frame, due)
    }

    /// Frames later than `time`, left in place.
    public func upcoming(after time: Double) -> [VideoFrame] { condition.withLock { frames.filter { $0.pts > time } } }
    /// Changes with every seek.
    public var currentGeneration: Int { condition.withLock { generation } }

    /// The first queued frame regardless of time; used to show a picture before the clock starts.
    public func peek() -> VideoFrame? { condition.withLock { frames.first } }

    /// Timestamps of the frame that belongs on screen at `time` and of the one after it.
    func steps(at time: Double) -> (current: Double?, next: Double?) {
        condition.withLock {
            // The renderer rounds to the nearest refresh, so it can be slightly ahead of the clock.
            let queued = frames.last { $0.pts <= time + 0.0001 }?.pts
            let current = [shown, queued].compactMap { $0 }.max() ?? frames.first?.pts
            return (current, current.flatMap { c in frames.first { $0.pts > c }?.pts })
        }
    }

    /// Make room when stepping: a hidden window never takes the frames that were stepped past.
    func discard(before time: Double) {
        condition.withLock {
            frames.removeAll { $0.pts < time }
            condition.broadcast()
        }
    }

    func reset(generation: Int) {
        condition.withLock {
            self.generation = generation
            frames.removeAll()
            shown = nil
            condition.broadcast()
        }
    }

    func abort() {
        condition.withLock {
            aborted = true
            frames.removeAll()
            condition.broadcast()
        }
    }
}
