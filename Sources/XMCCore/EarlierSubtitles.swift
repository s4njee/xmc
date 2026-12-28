import CFFmpeg
import Foundation

/// A seek lands on a keyframe, and a subtitle that is still showing may have begun before that.
/// This reads the seconds before the target again, for subtitles only and through its own
/// demuxer, so playback does not wait for it.
final class EarlierSubtitles: @unchecked Sendable {
    /// Hardly any subtitle stays longer.
    static let reach = 10.0

    private let queue = DispatchQueue(label: "xmc.earlier-subtitles", qos: .userInitiated)
    private let lock = NSLock()
    private var latest = 0
    private let source: MediaSource
    private var file: MediaFile?
    private var failed = false

    init(_ source: MediaSource) { self.source = source }

    /// Hands over every subtitle packet from the time before `target`. A newer request, or
    /// `cancel`, ends this one.
    func read(before target: Double, _ handle: @escaping (Packet) -> Void) {
        let ticket = lock.withLock { latest += 1; return latest }
        queue.async { [weak self] in self?.run(target, ticket, handle) }
    }

    func cancel() { lock.withLock { latest += 1 } }

    private func isCurrent(_ ticket: Int) -> Bool { lock.withLock { latest == ticket } }

    private func run(_ target: Double, _ ticket: Int, _ handle: (Packet) -> Void) {
        guard isCurrent(ticket), !failed else { return }
        if file == nil {
            guard let opened = try? MediaFile(source) else { failed = true; return }
            // Something has to tell how far we are, as subtitles can be minutes apart. Audio is smallest.
            let guide = (opened.audioStream ?? opened.videoStream)?.pointee.index
            for i in 0..<Int32(opened.context.pointee.nb_streams) where i != guide && !opened.subtitleStreams.contains(i) {
                opened.stream(i)?.pointee.discard = AVDISCARD_ALL
            }
            file = opened
        }
        guard let file else { return }
        file.seek(to: max(0, target - Self.reach))
        while isCurrent(ticket), let packet = av_packet_alloc() {
            guard av_read_frame(file.context, packet) >= 0, let stream = file.stream(packet.pointee.stream_index) else {
                return PacketBuffer.release(packet)
            }
            if file.subtitleStreams.contains(packet.pointee.stream_index) { handle(packet); continue }
            let time = packet.pointee.dts == XMC_NOPTS ? 0 : Double(packet.pointee.dts) * av_q2d(stream.pointee.time_base) - file.startTime
            PacketBuffer.release(packet)
            if time >= target { return }
        }
    }
}
