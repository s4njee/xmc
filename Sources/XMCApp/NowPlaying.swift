import AppKit
import MediaPlayer

/// Control Centre, media keys and headphone buttons.
@MainActor
final class NowPlaying {
    var onCommand: ((Command) -> Void)?
    var onSeek: ((Double) -> Void)?

    init() {
        let center = MPRemoteCommandCenter.shared()
        func add(_ remote: MPRemoteCommand, _ body: @escaping @MainActor (MPRemoteCommandEvent) -> Void) {
            remote.addTarget { event in
                DispatchQueue.main.async { body(event) }
                return .success
            }
        }
        add(center.togglePlayPauseCommand) { [weak self] _ in self?.onCommand?(.playPause) }
        add(center.playCommand) { [weak self] _ in if self?.playing == false { self?.onCommand?(.playPause) } }
        add(center.pauseCommand) { [weak self] _ in if self?.playing == true { self?.onCommand?(.playPause) } }
        add(center.nextTrackCommand) { [weak self] _ in self?.onCommand?(.nextFile) }
        add(center.previousTrackCommand) { [weak self] _ in self?.onCommand?(.previousFile) }
        center.skipForwardCommand.preferredIntervals = [5]
        center.skipBackwardCommand.preferredIntervals = [5]
        add(center.skipForwardCommand) { [weak self] _ in self?.onCommand?(.forward) }
        add(center.skipBackwardCommand) { [weak self] _ in self?.onCommand?(.back) }
        add(center.changePlaybackPositionCommand) { [weak self] event in
            if let event = event as? MPChangePlaybackPositionCommandEvent { self?.onSeek?(event.positionTime) }
        }
    }

    private var playing = false

    func update(title: String, time: Double, duration: Double, speed: Double, playing: Bool) {
        self.playing = playing
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: title, MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: time, MPNowPlayingInfoPropertyPlaybackRate: playing ? speed : 0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1,
        ]
        MPNowPlayingInfoCenter.default().playbackState = playing ? .playing : .paused
    }

    func clear() {
        playing = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
    }
}
