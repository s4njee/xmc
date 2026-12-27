import AVFoundation
import CAudioRing

/// Plays the ring buffer on the default output device.
final class AudioOutput: @unchecked Sendable {
    let ring: AudioRing
    let engine = AVAudioEngine()
    private let node: AVAudioSourceNode
    private let queue = DispatchQueue(label: "xmc.audio-output")
    private var observer: NSObjectProtocol?
    private var wantsRunning = false
    private var recovery = 0
    private let onLatency: (Double) -> Void
    /// The device went away and nothing replaced it.
    private let onFailure: () -> Void

    /// What the default output device takes: its sample rate, and 2, 6 or 8 channels.
    static func deviceFormat() -> (rate: Int, channels: Int)? {
        let engine = AVAudioEngine()
        // The node does not keep its engine alive, and reading it after the engine is gone crashes.
        return withExtendedLifetime(engine) {
            let format = engine.outputNode.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { return nil }
            return (Int(format.sampleRate), format.channelCount >= 8 ? 8 : format.channelCount >= 6 ? 6 : 2)
        }
    }

    /// The channel orders FFmpeg uses for stereo, 5.1 and 7.1, in Core Audio's terms.
    static func format(rate: Int, channels: Int) -> AVAudioFormat? {
        let tag = channels == 8 ? kAudioChannelLayoutTag_WAVE_7_1 : channels == 6 ? kAudioChannelLayoutTag_WAVE_5_1_B : kAudioChannelLayoutTag_Stereo
        return AVAudioChannelLayout(layoutTag: tag).map { AVAudioFormat(standardFormatWithSampleRate: Double(rate), channelLayout: $0) }
    }

    /// `offline` renders on request instead of to a device; for tests.
    init?(sampleRate: Int, channels: Int, volume: Float, offline: Bool = false,
          onLatency: @escaping (Double) -> Void, onFailure: @escaping () -> Void = {}) {
        guard let ring = AudioRing(channels: channels, seconds: 1, sampleRate: Double(sampleRate)),
              let format = Self.format(rate: sampleRate, channels: channels) else { return nil }
        self.ring = ring
        self.onLatency = onLatency
        self.onFailure = onFailure

        let raw = ring.raw // plain pointer: no reference counting on the audio thread
        node = AVAudioSourceNode(format: format) { isSilence, timestamp, frameCount, output in
            let buffers = UnsafeMutableAudioBufferListPointer(output)
            guard buffers.count >= channels else { return noErr }
            let stamp = timestamp.pointee
            let ticks = stamp.mFlags.contains(.hostTimeValid) ? stamp.mHostTime : mach_absolute_time()
            // A fixed-size tuple lives on the stack: nothing is allocated here.
            typealias Channel = UnsafeMutablePointer<Float>
            guard let first = buffers[0].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            var planes = (first, first, first, first, first, first, first, first)
            let produced = withUnsafeMutablePointer(to: &planes) {
                $0.withMemoryRebound(to: Channel.self, capacity: 8) { planes -> Int32 in
                    for i in 1..<channels {
                        guard let data = buffers[i].mData?.assumingMemoryBound(to: Float.self) else { return 0 }
                        planes[i] = data
                    }
                    return xmc_ring_render(raw, planes, Int32(channels), Int32(frameCount), ticks)
                }
            }
            isSilence.pointee = ObjCBool(produced == 0)
            return noErr
        }
        if offline {
            do { try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096) } catch { return nil }
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = volume
        connectMixer()

        // Changing device or sample rate stops the engine; bring it back on the new device.
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            // Never call the engine from inside its own notification: it can deadlock.
            self?.queue.async { self?.recover() }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        engine.stop() // before the ring goes away
    }

    /// Left to itself the mixer puts out stereo and drops every other channel.
    private func connectMixer() {
        let device = engine.outputNode.outputFormat(forBus: 0)
        let format = device.channelCount >= 6
            ? Self.format(rate: Int(device.sampleRate), channels: device.channelCount >= 8 ? 8 : 6) : nil
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: format)
    }

    /// The new device may need a moment, notably Bluetooth, so keep trying for a few seconds.
    private func recover() {
        recovery += 1
        attempt(recovery, 0)
    }

    private func attempt(_ id: Int, _ tries: Int) {
        guard wantsRunning, id == recovery else { return }
        engine.stop()
        let device = engine.outputNode.outputFormat(forBus: 0)
        if device.sampleRate > 0, device.channelCount > 0 {
            connectMixer() // the old connection still has the previous device's format
            if (try? startEngine()) != nil { return }
        }
        guard tries < 30 else {
            wantsRunning = false
            return onFailure()
        }
        queue.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.attempt(id, tries + 1) }
    }

    private func startEngine() throws {
        try engine.start()
        reportLatency()
        // Bluetooth devices only know their real latency once audio is flowing.
        for delay in [0.5, 2] {
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.wantsRunning, self.engine.isRunning else { return }
                self.reportLatency()
            }
        }
    }

    private func reportLatency() { onLatency(engine.outputNode.presentationLatency) }

    var volume: Float {
        get { engine.mainMixerNode.outputVolume }
        set { engine.mainMixerNode.outputVolume = newValue }
    }

    func start() throws {
        try queue.sync {
            wantsRunning = true
            do {
                try startEngine()
            } catch {
                // The device may have changed while paused, which leaves a stale connection.
                engine.stop()
                connectMixer()
                do { try startEngine() } catch { wantsRunning = false; throw error }
            }
        }
    }

    func pause() {
        queue.sync {
            wantsRunning = false
            engine.pause()
        }
    }

    func stop() {
        queue.sync {
            wantsRunning = false
            engine.stop()
        }
    }

    /// Behaves like the system after the output device changed; for tests.
    func simulateDeviceChange() {
        queue.sync { engine.stop() }
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
    }
}
