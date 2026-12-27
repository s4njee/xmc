import Metal
import QuartzCore
import XMCCore

/// Draws a player into textures that belong to someone else, for hosts with a Metal scene of
/// their own. For an ordinary window, `PlayerView` is simpler and paces frames better.
///
/// Use it from one thread, and with nothing else that takes frames from the same player.
public final class PlayerSurface {
    public let player: Player
    public var options = RenderOptions()
    private let renderer: VideoRenderer
    private var current: VideoFrame?

    public init(player: Player, device: MTLDevice) throws {
        self.player = player
        renderer = try VideoRenderer(device: device)
    }

    /// The picture that was drawn last.
    public var currentFrame: VideoFrame? { current }

    /// Encodes the picture due at `hostTime`, with subtitles, into `texture`: a render target in
    /// `VideoRenderer.outputFormat` or `VideoRenderer.linearFormat`. The caller commits.
    /// Returns false while there is nothing to show yet.
    @discardableResult
    public func draw(into texture: MTLTexture, commands: MTLCommandBuffer, at hostTime: Double = CACurrentMediaTime()) -> Bool {
        if let next = player.frames.dequeue(at: player.clock.time(atHost: hostTime)) {
            player.stats.addDropped(next.dropped)
            current = next.frame
        } else if current == nil {
            current = player.frames.peek() // audio is still starting
        }
        guard let current else { return false }
        let subtitle = renderer.geometry(for: current, width: texture.width, height: texture.height, options: options)
            .flatMap { player.subtitles.image(at: current.pts, $0) }
        return renderer.encode(current, subtitle: subtitle, into: texture, options: options, commands: commands)
    }
}
