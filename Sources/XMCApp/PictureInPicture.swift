import AVKit
import XMCCore
import XMCRender

/// System Picture in Picture on top of the direct path. The system draws the window and its
/// buttons and asks here what the player is doing.
@MainActor
final class PictureInPicture: NSObject, AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    var player: () -> Player? = { nil }
    var duration: () -> Double = { 0 }
    /// Ends with the reason when it could not start.
    var onChange: (_ active: Bool, _ problem: String?) -> Void = { _, _ in }

    private var controller: AVPictureInPictureController?
    private var waiting: Timer?
    private(set) var isActive = false

    /// The layer needs a moment on screen before the system accepts it.
    func start(_ layer: AVSampleBufferDisplayLayer) {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return onChange(false, "Picture in Picture is not available on this Mac") }
        if controller == nil {
            controller = AVPictureInPictureController(contentSource: .init(sampleBufferDisplayLayer: layer, playbackDelegate: self))
            controller?.delegate = self
        }
        let end = Date().addingTimeInterval(3)
        waiting?.invalidate()
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, let controller = self.controller else { return timer.invalidate() }
                if controller.isPictureInPicturePossible {
                    timer.invalidate()
                    controller.startPictureInPicture()
                } else if Date() > end {
                    timer.invalidate()
                    self.finish("Picture in Picture could not start")
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        waiting = timer
    }

    func stop() {
        waiting?.invalidate()
        controller?.stopPictureInPicture()
    }

    /// Playing, pausing or a new file: the system asks again.
    func refresh() { if isActive { controller?.invalidatePlaybackState() } }

    private func finish(_ problem: String?) {
        isActive = false
        onChange(false, problem)
    }

    // MARK: AVPictureInPictureControllerDelegate

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        MainActor.assumeIsolated { isActive = true; onChange(true, nil) }
    }
    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        MainActor.assumeIsolated { finish(nil) }
    }
    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        MainActor.assumeIsolated { finish(error.localizedDescription) }
    }

    // MARK: AVPictureInPictureSampleBufferPlaybackDelegate

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {
        MainActor.assumeIsolated {
            guard let player = player(), player.intendsToPlay != playing else { return }
            player.togglePause()
        }
    }
    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
        MainActor.assumeIsolated {
            let length = duration()
            // An endless range is how the system is told that something is live.
            return length > 0 ? CMTimeRange(start: .zero, duration: CMTime(seconds: length, preferredTimescale: 1000))
                : CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
        }
    }
    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool {
        MainActor.assumeIsolated { player()?.intendsToPlay != true }
    }
    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController, didTransitionToRenderSize size: CMVideoDimensions) {}
    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController, skipByInterval interval: CMTime, completion: @escaping () -> Void) {
        MainActor.assumeIsolated { player()?.seek(by: interval.seconds) }
        completion()
    }
}
