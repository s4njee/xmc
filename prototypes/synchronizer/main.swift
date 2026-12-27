import AVFoundation
import CoreMedia

// Plan E1.6: how AVSampleBufferRenderSynchronizer behaves as a player's clock. Plays silence.
let synchronizer = AVSampleBufferRenderSynchronizer(), renderer = AVSampleBufferAudioRenderer()
synchronizer.addRenderer(renderer)
var asbd = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                       mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
var format: CMAudioFormatDescription?
CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format)

func fill(from start: Double, seconds: Double) {
    for i in 0..<Int(seconds * 10) {
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: 4800 * 8, blockAllocator: nil, customBlockSource: nil,
                                           offsetToData: 0, dataLength: 4800 * 8, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        CMBlockBufferFillDataBytes(with: 0, blockBuffer: block!, offsetIntoDestination: 0, dataLength: 4800 * 8)
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block!, formatDescription: format!, sampleCount: 4800,
            presentationTimeStamp: CMTime(seconds: start + Double(i) / 10, preferredTimescale: 48000), packetDescriptions: nil, sampleBufferOut: &sample)
        renderer.enqueue(sample!)
    }
}
let host = CMClockGetHostTimeClock()
func now() -> Double { CMClockGetTime(host).seconds }
func media() -> Double { CMTimebaseGetTime(synchronizer.timebase).seconds }

/// Seconds from asking for playback until the clock really moves.
func begin(at time: Double) -> Double {
    let asked = now()
    synchronizer.setRate(1, time: CMTime(seconds: time, preferredTimescale: 48000))
    while media() <= time + 0.0005 && now() < asked + 3 { usleep(200) }
    return now() - asked - max(0, media() - time)
}
fill(from: 0, seconds: 15)
print(String(format: "first start: %.0f ms", begin(at: 0) * 1000))
var offsets = [Double]()
let end = now() + 8
while now() < end { offsets.append(media() - now()); usleep(4000) }
let base = offsets[offsets.count / 10]
let errors = offsets.dropFirst(offsets.count / 10).map { ($0 - base) * 1000 }
let steps = zip(offsets.dropFirst(), offsets).map { abs($0 - $1) * 1000 }.sorted()
print(String(format: "clock against host over 7 s: drift %.2f ms, widest %.2f ms; change between reads p99 %.3f ms, worst %.3f ms",
             errors.last!, errors.map(abs).max()!, steps[steps.count * 99 / 100], steps.last!))
var seeks = [Double]()
for target in [3.0, 8, 1, 6, 10] {
    synchronizer.setRate(0, time: CMTime(seconds: target, preferredTimescale: 48000))
    renderer.flush()
    fill(from: target, seconds: 2)
    seeks.append(begin(at: target) * 1000)
    usleep(300_000)
}
print("restart after a seek (ms):", seeks.map { String(format: "%.0f", $0) }.joined(separator: " "))
let asked = now()
synchronizer.rate = 0
let at = media(); usleep(50_000)
print(String(format: "pause: clock ran on for %.1f ms, call took %.1f ms", (media() - at) * 1000, (now() - asked - 0.05) * 1000))
