import CFFmpeg
import Foundation

typealias Packet = UnsafeMutablePointer<AVPacket>

enum MediaKind: Int, CaseIterable { case video, audio, subtitle }

/// "Restart from here": a seek, and also a track switch or speed change at the same position.
struct Restart: Codable {
    /// Every restart gets a new generation. Threads drop anything that belongs to an older one.
    var generation = 0
    /// Media time playback resumes from.
    var target = 0.0
    /// Where to put the demuxer; nil leaves it where it is (opening a file).
    var container: Double?
    /// Exact restarts show the frame at `target`; others show the nearest keyframe before it.
    var exact = true
    var speed = 1.0
    var audioStream: Int32 = -1
    /// How often the demuxer has already been moved further back for this target.
    var attempt = 0
}

/// Per-stream packet queues sharing one lock, with back-pressure on the demuxer.
final class PacketBuffer: @unchecked Sendable {
    struct Limits {
        var seconds = 2.0
        var packetsWithoutTimestamps = 200
        /// Stop here once no stream is starving.
        var bytes = 64 << 20
        /// Stop here even if a stream is starving, so bad interleaving cannot eat all memory.
        var hardBytes = 256 << 20
        /// Video this far ahead of missing audio means that the audio is not coming.
        var hole = 5.0
    }

    enum DemuxEvent { case read, restart(Restart), aborted }
    /// `.starving` (audio only): plenty of video is waiting but this track has nothing, so it has
    /// a hole or ended early.
    enum Event { case packet(Packet), restart(Restart), end, aborted, starving }

    private struct Lane {
        var packets: [Packet] = []
        var head = 0
        var timeBase = 0.0
        /// Active lanes hold the demuxer back when full and pull it when empty.
        var active = false
        var isEmpty: Bool { head == packets.count }
        var count: Int { packets.count - head }

        /// nil without usable timestamps.
        var seconds: Double? {
            guard let last = packets.last, !isEmpty else { return 0 }
            let a = packets[head].pointee.dts, b = last.pointee.dts
            return a != XMC_NOPTS && b != XMC_NOPTS && b > a ? Double(b - a) * timeBase : nil
        }

        func isFull(_ limits: Limits) -> Bool {
            if isEmpty { return false }
            return seconds.map { $0 >= limits.seconds } ?? (count >= limits.packetsWithoutTimestamps)
        }
    }

    private let limits: Limits
    private let condition = NSCondition()
    private var lanes = [Lane](repeating: Lane(), count: MediaKind.allCases.count)
    private var bytes = 0
    private var ended = false
    private var problem: String?
    private var aborted = false
    private var current = Restart()

    init(limits: Limits = Limits()) { self.limits = limits }

    deinit { freeAll() }

    var bytesQueued: Int { condition.withLock { bytes } }
    func count(_ kind: MediaKind) -> Int { condition.withLock { lanes[kind.rawValue].count } }

    var status: PipelineStatus {
        condition.withLock {
            var status = PipelineStatus()
            (status.generation, status.hasEnded, status.problem, status.bytes) = (current.generation, ended, problem, bytes)
            status.secondsQueued = lanes.filter(\.active).map { $0.seconds ?? Double($0.count) / 25 }.min() ?? 0
            status.videoPackets = lanes[MediaKind.video.rawValue].count
            status.audioPackets = lanes[MediaKind.audio.rawValue].count
            return status
        }
    }

    private var shouldWait: Bool {
        if ended || bytes >= limits.hardBytes { return true }
        let active = lanes.filter(\.active)
        if active.contains(where: \.isEmpty) { return false }
        return bytes >= limits.bytes || active.allSatisfy { $0.isFull(limits) }
    }

    // MARK: Control

    /// Throw everything away and have every thread start over.
    func restart(_ request: Restart) {
        condition.withLock {
            current = request
            ended = false
            freeAll()
            condition.broadcast()
        }
    }

    func abort() {
        condition.withLock {
            aborted = true
            freeAll()
            condition.broadcast()
        }
    }

    // MARK: Demuxer side

    /// Block until there is something to do. `generation` is the last restart the demuxer handled.
    func next(after generation: Int) -> DemuxEvent {
        condition.lock()
        defer { condition.unlock() }
        while true {
            if aborted { return .aborted }
            if current.generation != generation { return .restart(current) }
            if !shouldWait { return .read }
            condition.wait()
        }
    }

    func configure(_ kind: MediaKind, active: Bool, timeBase: Double) {
        condition.withLock {
            lanes[kind.rawValue].active = active
            lanes[kind.rawValue].timeBase = timeBase
        }
    }

    /// Takes ownership of `packet`.
    func push(_ packet: Packet, to kind: MediaKind, generation: Int) {
        condition.withLock {
            if aborted || generation != current.generation { return Self.release(packet) }
            lanes[kind.rawValue].packets.append(packet)
            bytes += Int(packet.pointee.size)
            condition.broadcast()
        }
    }

    func finish(generation: Int, problem: String? = nil) {
        condition.withLock {
            guard generation == current.generation else { return }
            ended = true
            self.problem = problem
            condition.broadcast()
        }
    }

    // MARK: Decoder side

    /// Block for the next packet, which the caller must free. After `.end`, call again with
    /// `drained: true` to sleep until a restart.
    func pop(_ kind: MediaKind, generation: Int, drained: Bool = false) -> Event {
        condition.lock()
        defer { condition.unlock() }
        let i = kind.rawValue
        while true {
            if aborted { return .aborted }
            if current.generation != generation { return .restart(current) }
            if !lanes[i].isEmpty { break }
            if ended && !drained { return .end }
            if kind == .audio, !ended {
                let video = lanes[MediaKind.video.rawValue]
                if video.active, !video.isEmpty, bytes >= limits.hardBytes || (video.seconds ?? 0) >= limits.hole { return .starving }
            }
            condition.wait()
        }
        let packet = lanes[i].packets[lanes[i].head]
        lanes[i].head += 1
        if lanes[i].head > 256 || lanes[i].isEmpty {
            lanes[i].packets.removeFirst(lanes[i].head)
            lanes[i].head = 0
        }
        bytes -= Int(packet.pointee.size)
        condition.broadcast()
        return .packet(packet)
    }

    static func release(_ packet: Packet) {
        var p: Packet? = packet
        av_packet_free(&p)
    }

    private func freeAll() {
        for i in lanes.indices {
            lanes[i].packets[lanes[i].head...].forEach(Self.release)
            lanes[i].packets.removeAll()
            lanes[i].head = 0
        }
        bytes = 0
    }
}
