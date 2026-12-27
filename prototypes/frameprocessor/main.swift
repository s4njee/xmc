import AVFoundation
import Accelerate
import MetalFX
import VideoToolbox

// Plan E9.1: what the system's frame processors do for a player. Quality is measured against real
// frames: drop every other one and rebuild it, or shrink a frame and enlarge it again.
// Usage: frameprocessor FILE.mp4 (1080p, SDR)
@main struct Main {
    static func makeBuffer(_ w: Int, _ h: Int, _ attributes: [String: Any], _ format: OSType) -> CVPixelBuffer {
        var a = attributes, b: CVPixelBuffer?
        a[kCVPixelBufferIOSurfacePropertiesKey as String] = [:] as [String: Any]
        a[kCVPixelBufferPixelFormatTypeKey as String] = nil
        CVPixelBufferCreate(nil, w, h, format, a as CFDictionary, &b)
        // Untagged buffers would be converted between colour spaces on the way.
        CVBufferSetAttachment(b!, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(b!, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(b!, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        return b!
    }
    static func format(_ attributes: [String: Any]) -> OSType {
        let f = attributes[kCVPixelBufferPixelFormatTypeKey as String]
        return (f as? OSType) ?? (f as? [OSType])?.first ?? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    }
    static var transfer: VTPixelTransferSession = { var s: VTPixelTransferSession?; VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &s); return s! }()
    static func convert(_ b: CVPixelBuffer, _ w: Int, _ h: Int, _ attributes: [String: Any] = [:], _ f: OSType) -> CVPixelBuffer {
        let out = makeBuffer(w, h, attributes, f)
        VTPixelTransferSessionTransferImage(transfer, from: b, to: out)
        return out
    }
    /// Brightness only, on 8-bit values.
    static func psnr(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Double {
        let f = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, w = CVPixelBufferGetWidth(a), h = CVPixelBufferGetHeight(a)
        let x = convert(a, w, h, [:], f), y = convert(b, w, h, [:], f)
        CVPixelBufferLockBaseAddress(x, .readOnly); CVPixelBufferLockBaseAddress(y, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(x, .readOnly); CVPixelBufferUnlockBaseAddress(y, .readOnly) }
        var sum = 0.0
        for row in 0..<h {
            let p = (CVPixelBufferGetBaseAddressOfPlane(x, 0)! + row * CVPixelBufferGetBytesPerRowOfPlane(x, 0)).assumingMemoryBound(to: UInt8.self)
            let q = (CVPixelBufferGetBaseAddressOfPlane(y, 0)! + row * CVPixelBufferGetBytesPerRowOfPlane(y, 0)).assumingMemoryBound(to: UInt8.self)
            for i in 0..<w { let d = Double(p[i]) - Double(q[i]); sum += d * d }
        }
        return 10 * log10(255 * 255 / max(sum / Double(w * h), 1e-9))
    }
    /// Plane by plane, so that no colour conversion can get in the way.
    static func planes(_ out: CVPixelBuffer, _ sources: [CVPixelBuffer], _ body: (Int, vImage_Buffer, [vImage_Buffer]) -> Void) {
        for b in sources { CVPixelBufferLockBaseAddress(b, .readOnly) }
        CVPixelBufferLockBaseAddress(out, [])
        defer { for b in sources { CVPixelBufferUnlockBaseAddress(b, .readOnly) }; CVPixelBufferUnlockBaseAddress(out, []) }
        func view(_ b: CVPixelBuffer, _ p: Int) -> vImage_Buffer {
            vImage_Buffer(data: CVPixelBufferGetBaseAddressOfPlane(b, p), height: vImagePixelCount(CVPixelBufferGetHeightOfPlane(b, p)),
                          width: vImagePixelCount(CVPixelBufferGetWidthOfPlane(b, p)), rowBytes: CVPixelBufferGetBytesPerRowOfPlane(b, p))
        }
        for p in 0..<2 { body(p, view(out, p), sources.map { view($0, p) }) }
    }
    static let video = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    static func blend(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> CVPixelBuffer {
        let out = makeBuffer(CVPixelBufferGetWidth(a), CVPixelBufferGetHeight(a), [:], video)
        planes(out, [a, b]) { p, d, s in
            for y in 0..<Int(d.height) {
                let o = (d.data + y * d.rowBytes).assumingMemoryBound(to: UInt8.self), i = (s[0].data + y * s[0].rowBytes).assumingMemoryBound(to: UInt8.self), j = (s[1].data + y * s[1].rowBytes).assumingMemoryBound(to: UInt8.self)
                for x in 0..<Int(d.width) * (p + 1) { o[x] = UInt8((Int(i[x]) + Int(j[x]) + 1) / 2) }
            }
        }
        CVBufferPropagateAttachments(a, out)
        return out
    }
    static func lanczos(_ b: CVPixelBuffer, _ w: Int, _ h: Int) -> CVPixelBuffer {
        let out = makeBuffer(w, h, [:], video)
        planes(out, [b]) { p, d, s in
            var d = d, s = s[0]
            if p == 0 { vImageScale_Planar8(&s, &d, nil, vImage_Flags(kvImageHighQualityResampling)) } else { vImageScale_CbCr8(&s, &d, nil, vImage_Flags(kvImageHighQualityResampling)) }
        }
        CVBufferPropagateAttachments(b, out)
        return out
    }
    static func report(_ name: String, _ ms: [Double], _ db: [Double]) {
        let t = ms.dropFirst(2).sorted(), q = db.sorted()
        guard !t.isEmpty, !q.isEmpty else { return print(name, "- no result") }
        print(name.padding(toLength: 44, withPad: " ", startingAt: 0), String(format: "median %6.1f ms  p95 %6.1f ms   PSNR median %.1f dB, worst %.1f dB", t[t.count / 2], t[t.count * 95 / 100], q[q.count / 2], q[0]))
    }

    static func main() async throws {
        let asset = AVURLAsset(url: URL(fileURLWithPath: CommandLine.arguments[1])), reader = try AVAssetReader(asset: asset)
        let track = try await asset.loadTracks(withMediaType: .video)[0]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        reader.add(output); reader.startReading()
        var frames = [CVPixelBuffer]()
        while frames.count < 81, let s = output.copyNextSampleBuffer() { if let b = CMSampleBufferGetImageBuffer(s) { frames.append(b) } }
        let w = CVPixelBufferGetWidth(frames[0]), h = CVPixelBufferGetHeight(frames[0])
        func time(_ i: Int) -> CMTime { CMTime(value: Int64(i), timescale: 24) }
        func now() -> Double { ProcessInfo.processInfo.systemUptime * 1000 }
        print("\(frames.count) frames, \(w)x\(h)")
        var blended = [Double]()
        for i in stride(from: 1, to: frames.count - 1, by: 2) { blended.append(psnr(blend(frames[i - 1], frames[i + 1]), frames[i])) }
        report("blending two frames (baseline)", [0, 0, 0], blended)

        guard #available(macOS 26.0, *) else { return print("frame processors need macOS 26") }
        print("supported: rate conversion \(VTFrameRateConversionConfiguration.isSupported), low-latency interpolation \(VTLowLatencyFrameInterpolationConfiguration.isSupported), super resolution \(VTSuperResolutionScalerConfiguration.isSupported), low-latency super resolution \(VTLowLatencySuperResolutionScalerConfiguration.isSupported)")

        for quality in [VTFrameRateConversionConfiguration.QualityPrioritization.normal, .quality] {
            guard VTFrameRateConversionConfiguration.isSupported, let c = VTFrameRateConversionConfiguration(frameWidth: w, frameHeight: h, usePrecomputedFlow: false,
                qualityPrioritization: quality, revision: VTFrameRateConversionConfiguration.defaultRevision) else { print("rate conversion: no configuration"); continue }
            let p = VTFrameProcessor(); try p.startSession(configuration: c)
            let f = format(c.sourcePixelBufferAttributes), g = format(c.destinationPixelBufferAttributes)
            var ms = [Double](), db = [Double]()
            for i in stride(from: 1, to: frames.count - 1, by: 2) {
                let a = convert(frames[i - 1], w, h, c.sourcePixelBufferAttributes, f), b = convert(frames[i + 1], w, h, c.sourcePixelBufferAttributes, f)
                let out = makeBuffer(w, h, c.destinationPixelBufferAttributes, g), start = now()
                let parameters = VTFrameRateConversionParameters(sourceFrame: VTFrameProcessorFrame(buffer: a, presentationTimeStamp: time(i - 1))!, nextFrame: VTFrameProcessorFrame(buffer: b, presentationTimeStamp: time(i + 1))!,
                    opticalFlow: nil, interpolationPhase: [0.5], submissionMode: .sequential, destinationFrames: [VTFrameProcessorFrame(buffer: out, presentationTimeStamp: time(i))!])!
                do { _ = try await p.process(parameters: parameters) } catch { print("rate conversion failed:", error.localizedDescription); break }
                ms.append(now() - start); db.append(psnr(out, frames[i]))
            }
            var four = [Double]()
            for i in stride(from: 1, to: 24, by: 2) {
                let a = convert(frames[i - 1], w, h, c.sourcePixelBufferAttributes, f), b = convert(frames[i], w, h, c.sourcePixelBufferAttributes, f), start = now()
                let outs = (1...4).map { VTFrameProcessorFrame(buffer: makeBuffer(w, h, c.destinationPixelBufferAttributes, g), presentationTimeStamp: CMTime(value: Int64((i - 1) * 5 + $0), timescale: 120))! }
                let parameters = VTFrameRateConversionParameters(sourceFrame: VTFrameProcessorFrame(buffer: a, presentationTimeStamp: time(i - 1))!, nextFrame: VTFrameProcessorFrame(buffer: b, presentationTimeStamp: time(i))!,
                    opticalFlow: nil, interpolationPhase: [0.2, 0.4, 0.6, 0.8], submissionMode: .sequential, destinationFrames: outs)!
                do { _ = try await p.process(parameters: parameters) } catch { print("four phases failed:", error.localizedDescription); break }
                four.append(now() - start)
            }
            p.endSession()
            if four.count > 3 { let t = four.dropFirst(2).sorted(); print(String(format: "  four pictures at once (24 to 120 fps, budget 41.7 ms): median %.1f ms", t[t.count / 2])) }
            report("rate conversion, \(quality == .normal ? "normal" : "quality")", ms, db)
        }
        for (w, h) in [(w, h), (1280, 720), (960, 540)] {
        let frames = w == CVPixelBufferGetWidth(frames[0]) ? frames : frames.map { lanczos($0, w, h) }
        if VTLowLatencyFrameInterpolationConfiguration.isSupported, let c = VTLowLatencyFrameInterpolationConfiguration(frameWidth: w, frameHeight: h, numberOfInterpolatedFrames: 1) {
            let p = VTFrameProcessor()
            do { try p.startSession(configuration: c) } catch { print("low-latency interpolation at \(w)x\(h): \(error.localizedDescription)"); continue }
            let f = format(c.sourcePixelBufferAttributes), g = format(c.destinationPixelBufferAttributes)
            var ms = [Double](), db = [Double]()
            for i in stride(from: 1, to: frames.count - 1, by: 2) {
                let a = convert(frames[i - 1], w, h, c.sourcePixelBufferAttributes, f), b = convert(frames[i + 1], w, h, c.sourcePixelBufferAttributes, f)
                let out = makeBuffer(w, h, c.destinationPixelBufferAttributes, g), start = now()
                let parameters = VTLowLatencyFrameInterpolationParameters(sourceFrame: VTFrameProcessorFrame(buffer: b, presentationTimeStamp: time(i + 1))!, previousFrame: VTFrameProcessorFrame(buffer: a, presentationTimeStamp: time(i - 1))!,
                    interpolationPhase: [0.5], destinationFrames: [VTFrameProcessorFrame(buffer: out, presentationTimeStamp: time(i))!])!
                do { _ = try await p.process(parameters: parameters) } catch { print("low-latency interpolation failed:", error.localizedDescription); break }
                ms.append(now() - start); db.append(psnr(out, frames[i]))
            }
            p.endSession()
            report("low-latency interpolation at \(w)x\(h)", ms, db)
        } else { print("low-latency interpolation: no configuration for \(w)x\(h)") }
        }

        // Enlarging: shrink to half with a good filter, enlarge again, compare.
        let small = (w / 2, h / 2), picks = stride(from: 0, to: 30, by: 1).map { frames[$0] }
        let halves = picks.map { lanczos($0, small.0, small.1) }
        report("Lanczos 2x (baseline)", [0, 0, 0], zip(halves, picks).map { psnr(lanczos($0, w, h), $1) })
        print("low-latency super resolution factors at \(small.0)x\(small.1):", VTLowLatencySuperResolutionScalerConfiguration.supportedScaleFactors(frameWidth: small.0, frameHeight: small.1))
        if VTLowLatencySuperResolutionScalerConfiguration.isSupported {
            let c = VTLowLatencySuperResolutionScalerConfiguration(frameWidth: small.0, frameHeight: small.1, scaleFactor: 2)
            let p = VTFrameProcessor(); try p.startSession(configuration: c)
            var ms = [Double](), db = [Double]()
            for (i, b) in halves.enumerated() {
                let a = convert(b, small.0, small.1, c.sourcePixelBufferAttributes, format(c.sourcePixelBufferAttributes)), out = makeBuffer(w, h, c.destinationPixelBufferAttributes, format(c.destinationPixelBufferAttributes)), start = now()
                do { _ = try await p.process(parameters: VTLowLatencySuperResolutionScalerParameters(sourceFrame: VTFrameProcessorFrame(buffer: a, presentationTimeStamp: time(i))!, destinationFrame: VTFrameProcessorFrame(buffer: out, presentationTimeStamp: time(i))!)) }
                catch { print("low-latency super resolution failed:", error.localizedDescription); break }
                ms.append(now() - start); db.append(psnr(out, picks[i]))
            }
            p.endSession()
            report("low-latency super resolution 2x", ms, db)
        }
        let device = MTLCreateSystemDefaultDevice()!, queue = device.makeCommandQueue()!
        let d = MTLFXSpatialScalerDescriptor()
        (d.inputWidth, d.inputHeight, d.outputWidth, d.outputHeight) = (small.0, small.1, w, h)
        (d.colorTextureFormat, d.outputTextureFormat, d.colorProcessingMode) = (.bgra8Unorm, .bgra8Unorm, .perceptual)
        if let scaler = d.makeSpatialScaler(device: device) {
            var ms = [Double](), db = [Double](), cache: CVMetalTextureCache?
            CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
            for (i, b) in halves.enumerated() {
                let bgra = kCVPixelFormatType_32BGRA, metal = [kCVPixelBufferMetalCompatibilityKey as String: true]
                let a = convert(b, small.0, small.1, metal, bgra), out = makeBuffer(w, h, metal, bgra)
                func texture(_ b: CVPixelBuffer) -> MTLTexture { var t: CVMetalTexture?; CVMetalTextureCacheCreateTextureFromImage(nil, cache!, b, nil, .bgra8Unorm, CVPixelBufferGetWidth(b), CVPixelBufferGetHeight(b), 0, &t); return CVMetalTextureGetTexture(t!)! }
                let t = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
                t.storageMode = .private; t.usage = scaler.outputTextureUsage
                let result = device.makeTexture(descriptor: t)!, commands = queue.makeCommandBuffer()!
                scaler.colorTexture = texture(a); scaler.outputTexture = result
                scaler.encode(commandBuffer: commands)
                let blit = commands.makeBlitCommandEncoder()!; blit.copy(from: result, to: texture(out)); blit.endEncoding()
                commands.commit(); await commands.completed()
                ms.append((commands.gpuEndTime - commands.gpuStartTime) * 1000); db.append(psnr(out, picks[i]))
            }
            report("MetalFX spatial 2x", ms, db)
        }
    }
}
