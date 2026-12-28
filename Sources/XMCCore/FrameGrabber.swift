import CFFmpeg
import Foundation

/// Fetches single pictures from a file through its own demuxer and decoder, so that playback is
/// not disturbed. For scrubber previews.
public final class FrameGrabber: @unchecked Sendable {
    private let queue = DispatchQueue(label: "xmc.grabber", qos: .userInitiated)
    private let lock = NSLock()
    private var wanted = 0
    private let source: MediaSource
    private let remote: RemotePreviews?
    private var opened: (file: MediaFile, video: VideoDecoder)?
    private var failed = false

    /// `isolation` as in `Player.Options`; only for local files.
    public init(url: URL, isolation: IsolatedDecoding? = nil) {
        source = MediaSource(url: url)
        remote = isolation.map { RemotePreviews(url, $0) }
    }

    init(_ source: MediaSource) {
        self.source = source
        remote = nil
    }

    /// Calls back on a private queue with the keyframe at or before `time`. A newer request
    /// replaces one that has not started, whose callback is then never called.
    public func frame(near time: Double, _ done: @escaping (VideoFrame) -> Void) {
        let ticket = lock.withLock { wanted += 1; return wanted }
        queue.async { [weak self] in
            guard let self, self.lock.withLock({ self.wanted == ticket }), let frame = self.grab(time) else { return }
            done(frame)
        }
    }

    /// Forget requests that have not started.
    public func cancel() { lock.withLock { wanted += 1 } }

    func grab(_ time: Double) -> VideoFrame? {
        if let remote { return remote.grab(time) }
        if opened == nil && !failed {
            failed = true // until proven otherwise; do not try again on every mouse move
            guard let file = try? MediaFile(source), let stream = file.videoStream, let info = file.info.video,
                  let video = try? VideoDecoder(stream: stream, startTime: file.startTime, info: info) else { return nil }
            file.keepOnlyVideo()
            opened = (file, video)
            failed = false
        }
        guard let (file, video) = opened else { return nil }
        file.seek(to: time)
        video.flush()
        var result: VideoFrame?
        // Without B-frames in the way one packet is enough, but give odd streams some room.
        for _ in 0..<300 where result == nil {
            guard let packet = av_packet_alloc() else { return nil }
            defer { PacketBuffer.release(packet) }
            guard av_read_frame(file.context, packet) >= 0 else {
                _ = video.decodeFrames(nil) { result = $0; return false }
                break
            }
            guard packet.pointee.stream_index == file.videoStream?.pointee.index else { continue }
            _ = video.decodeFrames(packet) { result = $0; return false }
            if result == nil, packet.pointee.flags & AV_PKT_FLAG_KEY != 0 {
                // Decoders hold frames back for reordering; draining gets this one out at once.
                _ = video.decodeFrames(nil) { result = $0; return false }
                if result == nil { video.flush() }
            }
        }
        return result
    }
}
