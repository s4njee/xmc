import CXMC
import Foundation
import Metal
import XMCCore
import XMCRender

/// The functions declared in xmc.h, for C and everything that can call C.
private final class Handle {
    let player: Player
    let surface: PlayerSurface

    init?(_ address: String, _ device: MTLDevice?) {
        let remote = address.hasPrefix("http://") || address.hasPrefix("https://")
        guard let device = device ?? MTLCreateSystemDefaultDevice() else { return nil }
        player = Player(url: (remote ? URL(string: address) : nil) ?? URL(fileURLWithPath: address))
        guard let surface = try? PlayerSurface(player: player, device: device) else { return nil }
        self.surface = surface
    }
}

private func handle(_ p: OpaquePointer?) -> Handle? { p.map { Unmanaged<Handle>.fromOpaque(UnsafeRawPointer($0)).takeUnretainedValue() } }
private func object<T>(_ p: UnsafeMutableRawPointer?, _ type: T.Type) -> T? { p.flatMap { Unmanaged<AnyObject>.fromOpaque($0).takeUnretainedValue() as? T } }

@_cdecl("xmc_api_version") public func xmcAPIVersion() -> Int32 { XMC_API_VERSION }

@_cdecl("xmc_create") public func xmcCreate(_ address: UnsafePointer<CChar>?, _ device: UnsafeMutableRawPointer?) -> OpaquePointer? {
    guard let address, let made = Handle(String(cString: address), object(device, MTLDevice.self)) else { return nil }
    made.player.open()
    return OpaquePointer(Unmanaged.passRetained(made).toOpaque())
}

@_cdecl("xmc_destroy") public func xmcDestroy(_ p: OpaquePointer?) {
    guard let p else { return }
    let owned = Unmanaged<Handle>.fromOpaque(UnsafeRawPointer(p)).takeRetainedValue()
    owned.player.close()
}

@_cdecl("xmc_set_playing") public func xmcSetPlaying(_ p: OpaquePointer?, _ playing: Bool) { playing ? handle(p)?.player.play() : handle(p)?.player.pause() }
@_cdecl("xmc_seek") public func xmcSeek(_ p: OpaquePointer?, _ seconds: Double) { handle(p)?.player.seek(to: seconds) }
@_cdecl("xmc_set_volume") public func xmcSetVolume(_ p: OpaquePointer?, _ volume: Float) { handle(p)?.player.setVolume(volume) }
@_cdecl("xmc_set_speed") public func xmcSetSpeed(_ p: OpaquePointer?, _ speed: Double) { handle(p)?.player.setSpeed(speed) }

@_cdecl("xmc_get_state") public func xmcGetState(_ p: OpaquePointer?) -> UInt32 {
    let state: xmc_state
    switch handle(p)?.player.currentState {
    case .idle, nil: state = XMC_IDLE
    case .opening: state = XMC_OPENING
    case .playing: state = XMC_PLAYING
    case .paused: state = XMC_PAUSED
    case .seeking: state = XMC_SEEKING
    case .buffering: state = XMC_BUFFERING
    case .ended: state = XMC_ENDED
    case .failed: state = XMC_FAILED
    }
    return state.rawValue
}
@_cdecl("xmc_get_time") public func xmcGetTime(_ p: OpaquePointer?) -> Double { handle(p)?.player.currentTime ?? 0 }
@_cdecl("xmc_get_duration") public func xmcGetDuration(_ p: OpaquePointer?) -> Double { handle(p)?.player.info?.duration ?? 0 }

@_cdecl("xmc_get_size") public func xmcGetSize(_ p: OpaquePointer?, _ width: UnsafeMutablePointer<Double>?, _ height: UnsafeMutablePointer<Double>?) -> Bool {
    guard let size = handle(p)?.player.info?.video?.displaySize else { return false }
    width?.pointee = Double(size.width)
    height?.pointee = Double(size.height)
    return true
}

@_cdecl("xmc_render") public func xmcRender(_ p: OpaquePointer?, _ commands: UnsafeMutableRawPointer?, _ texture: UnsafeMutableRawPointer?, _ hostTime: Double) -> Bool {
    guard let h = handle(p), let commands = object(commands, MTLCommandBuffer.self), let texture = object(texture, MTLTexture.self),
          texture.pixelFormat == VideoRenderer.outputFormat || texture.pixelFormat == VideoRenderer.linearFormat else { return false }
    return h.surface.draw(into: texture, commands: commands, at: hostTime)
}
