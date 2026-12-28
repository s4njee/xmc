import CFFmpeg
import CoreVideo
import Metal
import simd
import XMCCore

public struct RenderError: Error {
    public let message: String
    public init(message: String) { self.message = message }
}

public struct RenderOptions: Equatable, Sendable {
    public var placement = Placement()
    public var filter = ScalingFilter.lanczos
    /// Bits per channel the display really has; colours are dithered down to it.
    public var displayBits = 10
    /// How many times brighter than SDR white the display can go right now; 1 on SDR displays.
    public var headroom = 1.0
    public var adjustments = Adjustments()
    public var shader: UserShader?
    public init() {}

    /// Whether the picture differs from what the system's own video layer would show.
    var needsProcessing: Bool {
        var plain = placement
        plain.fill = false // the system layer can do that one
        return plain != Placement() || adjustments != Adjustments() || shader != nil
    }
}

/// Draws one video frame into a texture. Knows nothing about windows or timing.
///
/// Scaling is separable: a horizontal pass per plane into intermediate textures, then one final
/// pass that scales vertically, converts to RGB, rotates and dithers.
///
/// `encode` must stay on one thread. `image(of:)` may be called from any, on a renderer that is
/// used for nothing else.
public final class VideoRenderer: @unchecked Sendable {
    let imageLock = NSLock()
    /// Values as encoded in the video, to be tagged with its colour space.
    public static let outputFormat = MTLPixelFormat.bgr10a2Unorm
    /// For HDR: linear BT.2020 light with SDR white at 1.0, already tone mapped to the display.
    public static let linearFormat = MTLPixelFormat.rgba16Float
    /// Nits that SDR white stands for (ITU-R BT.2408).
    static let sdrWhite = 203.0

    /// Layouts must match the structs of the same name in Shaders.swift.
    private struct Pass { var taps: Int32; var antiring: Float }
    private struct Uniforms {
        var toRGB: simd_float3x3
        var offset: SIMD3<Float>
        var rotation: SIMD4<Int32>
        var origin: SIMD2<Int32>
        var shift: SIMD2<Int32>
        var isRGB: UInt32
        var dither: Float
        var transfer: UInt32
        var linear: UInt32
        var sourcePeak: Float
        var targetPeak: Float
        var sampleScale: Float
        var dolbyVision: UInt32
        var adjust: SIMD4<Float>
        var adjusts: UInt32
    }

    private struct Overlay { var rect: SIMD4<Float>; var transfer: UInt32 }

    private struct Table { let pass: Pass; let buffer: MTLBuffer }

    public let device: MTLDevice
    private let queue: MTLCommandQueue
    private let finalPipelines, overlayPipelines: [MTLPixelFormat: MTLRenderPipelineState]
    private let horizontalPipelines: [MTLPixelFormat: MTLRenderPipelineState]
    private let cache: CVMetalTextureCache
    private var tables: [(axis: ScaleAxis, table: Table)] = []
    private var intermediates: [Int: MTLTexture] = [:]
    private lazy var emptyVision = device.makeBuffer(length: MemoryLayout<XMCDolbyVision>.stride)
    private var overlayTexture: (image: SubtitleImage, texture: MTLTexture)?

    public init(device: MTLDevice) throws {
        guard let queue = device.makeCommandQueue() else { throw RenderError(message: "No Metal command queue") }
        let library = try device.makeLibrary(source: shaderSource, options: nil)
        func pipeline(_ fragment: String, _ format: MTLPixelFormat, vertex: String = "cover_vertex", blend: Bool = false) throws -> MTLRenderPipelineState {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: vertex)
            descriptor.fragmentFunction = library.makeFunction(name: fragment)
            let target = descriptor.colorAttachments[0]!
            target.pixelFormat = format
            if blend { // premultiplied
                target.isBlendingEnabled = true
                (target.sourceRGBBlendFactor, target.destinationRGBBlendFactor) = (.one, .oneMinusSourceAlpha)
                (target.sourceAlphaBlendFactor, target.destinationAlphaBlendFactor) = (.one, .oneMinusSourceAlpha)
            }
            return try device.makeRenderPipelineState(descriptor: descriptor)
        }
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        guard let cache else { throw RenderError(message: "No Metal texture cache") }
        self.device = device
        self.queue = queue
        self.cache = cache
        let outputs = [Self.outputFormat, Self.linearFormat]
        finalPipelines = try Dictionary(uniqueKeysWithValues: outputs.map { ($0, try pipeline("final_fragment", $0)) })
        overlayPipelines = try Dictionary(uniqueKeysWithValues: outputs.map { ($0, try pipeline("overlay_fragment", $0, vertex: "overlay_vertex", blend: true)) })
        horizontalPipelines = try Dictionary(uniqueKeysWithValues: [.r16Unorm, .rg16Unorm, .rgba16Unorm].map {
            ($0, try pipeline("horizontal_fragment", $0))
        })
    }

    /// Encode `frame` (or black) into `texture`. The caller presents and commits.
    public func encode(_ frame: VideoFrame?, subtitle: SubtitleImage? = nil, into texture: MTLTexture,
                       options: RenderOptions = RenderOptions()) -> MTLCommandBuffer? {
        guard let commands = queue.makeCommandBuffer(),
              encode(frame, subtitle: subtitle, into: texture, options: options, commands: commands) else { return nil }
        return commands
    }

    /// The same, into a command buffer of the caller's.
    public func encode(_ frame: VideoFrame?, subtitle: SubtitleImage?, into texture: MTLTexture, options: RenderOptions,
                       commands: MTLCommandBuffer) -> Bool {
        let draw = frame.flatMap { prepare($0, commands, texture, options) }
        // The user's shader reads the finished picture, so that has to go into a texture first.
        let shader = frame == nil ? nil : options.shader?.pipelines[texture.pixelFormat]
        let first = shader == nil ? texture : intermediate(2, texture.pixelFormat, texture.width, texture.height)
        guard let first, var encoder = begin(commands, first, clear: true) else { return false }
        draw?(encoder)
        if let shader {
            encoder.endEncoding()
            guard let second = begin(commands, texture, clear: false) else { return false }
            encoder = second
            var time = Float(frame?.pts ?? 0)
            encoder.setRenderPipelineState(shader)
            encoder.setFragmentBytes(&time, length: 4, index: 0)
            encoder.setFragmentTexture(first, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        if let subtitle { self.draw(subtitle, encoder, texture, frame?.color.transfer ?? .sdr) }
        encoder.endEncoding()
        return true
    }

    /// Where `frame` ends up in a view of this size, for placing subtitles.
    public func geometry(for frame: VideoFrame, width: Int, height: Int, options: RenderOptions, bottomInset: Int = 0) -> SubtitleGeometry? {
        let size = frame.displaySize
        guard let l = options.placement.layout(pictureWidth: size.width, pictureHeight: size.height, viewWidth: width, viewHeight: height) else { return nil }
        let fullWidth = Double(l.width) / l.cropWidth, fullHeight = Double(l.height) / l.cropHeight
        let turned = frame.rotation == 90 || frame.rotation == 270
        return SubtitleGeometry(
            viewWidth: width, viewHeight: height,
            videoX: l.x - Int((l.cropX * fullWidth).rounded()), videoY: l.y - Int((l.cropY * fullHeight).rounded()),
            videoWidth: Int(fullWidth.rounded()), videoHeight: Int(fullHeight.rounded()),
            sourceWidth: turned ? frame.height : frame.width, sourceHeight: turned ? frame.width : frame.height,
            bottomInset: bottomInset)
    }

    private func draw(_ image: SubtitleImage, _ encoder: MTLRenderCommandEncoder, _ target: MTLTexture, _ transfer: ColorInfo.Transfer) {
        if overlayTexture?.image !== image {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: image.width, height: image.height, mipmapped: false)
            descriptor.storageMode = .shared
            // A new texture each time: the GPU may still be reading the previous one.
            guard let texture = device.makeTexture(descriptor: descriptor) else { return }
            texture.replace(region: MTLRegionMake2D(0, 0, image.width, image.height), mipmapLevel: 0,
                            withBytes: image.pixels, bytesPerRow: image.width * 4)
            overlayTexture = (image, texture)
        }
        let w = Double(target.width), h = Double(target.height)
        var overlay = Overlay(
            rect: [Float(image.x / w * 2 - 1), Float(1 - image.y / h * 2),
                   Float((image.x + image.displayWidth) / w * 2 - 1), Float(1 - (image.y + image.displayHeight) / h * 2)],
            transfer: target.pixelFormat == Self.linearFormat ? 3 : transfer == .pq ? 1 : transfer == .hlg ? 2 : 0)
        encoder.setViewport(MTLViewport(originX: 0, originY: 0, width: w, height: h, znear: 0, zfar: 1))
        guard let pipeline = overlayPipelines[target.pixelFormat] else { return }
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(&overlay, length: MemoryLayout<Overlay>.stride, index: 0)
        encoder.setFragmentBytes(&overlay, length: MemoryLayout<Overlay>.stride, index: 0)
        encoder.setFragmentTexture(overlayTexture?.texture, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    private func begin(_ commands: MTLCommandBuffer, _ target: MTLTexture, clear: Bool) -> MTLRenderCommandEncoder? {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = clear ? .clear : .dontCare
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        pass.colorAttachments[0].storeAction = .store
        return commands.makeRenderCommandEncoder(descriptor: pass)
    }

    /// Runs the horizontal passes and returns the final one, to be drawn into the output.
    private func prepare(_ frame: VideoFrame, _ commands: MTLCommandBuffer, _ target: MTLTexture,
                         _ options: RenderOptions) -> ((MTLRenderCommandEncoder) -> Void)? {
        let display = frame.displaySize
        guard let layout = options.placement.layout(pictureWidth: display.width, pictureHeight: display.height,
                                                    viewWidth: target.width, viewHeight: target.height) else { return nil }
        let color = frame.color, deep = color.bitDepth > 8
        let planes: [(MTLPixelFormat, MTLPixelFormat)] = color.isRGB
            ? [(.bgra8Unorm, .rgba16Unorm)]
            : [(deep ? .r16Unorm : .r8Unorm, .r16Unorm), (deep ? .rg16Unorm : .rg8Unorm, .rg16Unorm)]
        let sources = planes.enumerated().compactMap { texture(frame.pixelBuffer, $1.0, plane: $0) }
        guard sources.count == planes.count else { return nil }

        // View pixels -> picture pixels. Rotation is clockwise as displayed; mirroring comes first in the file.
        let turned = frame.rotation == 90 || frame.rotation == 270
        let w = turned ? layout.height : layout.width, h = turned ? layout.width : layout.height
        var rotation: SIMD4<Int32>, shift: SIMD2<Int32>
        switch frame.rotation {
        case 90: rotation = [0, 1, -1, 0]; shift = [0, Int32(h - 1)]
        case 180: rotation = [-1, 0, 0, -1]; shift = [Int32(w - 1), Int32(h - 1)]
        case 270: rotation = [0, -1, 1, 0]; shift = [Int32(w - 1), 0]
        default: rotation = [1, 0, 0, 1]; shift = [0, 0]
        }
        if frame.isMirrored {
            rotation.x *= -1; rotation.y *= -1
            shift.x = Int32(w - 1) - shift.x
        }

        // The crop is centred, so rotation only swaps its axes.
        let cropX = turned ? (layout.cropY, layout.cropHeight) : (layout.cropX, layout.cropWidth)
        let cropY = turned ? (layout.cropX, layout.cropWidth) : (layout.cropY, layout.cropHeight)
        let fw = Double(frame.width), fh = Double(frame.height)
        let across = ScaleAxis(start: cropX.0 * fw, length: cropX.1 * fw, output: w, filter: options.filter)
        let down = ScaleAxis(start: cropY.0 * fh, length: cropY.1 * fh, output: h, filter: options.filter)

        var vertical: [Table] = [], textures: [MTLTexture] = []
        for (i, source) in sources.enumerated() {
            var x = across, y = down
            if i == 1 {
                x.shift = color.chromaShiftX; x.site = color.chromaShiftX > 0 ? color.chromaSiteX : 0
                y.shift = color.chromaShiftY; y.site = color.chromaShiftY > 0 ? color.chromaSiteY : 0
            }
            guard let tableX = table(x), let tableY = table(y), let input = CVMetalTextureGetTexture(source) else { return nil }
            vertical.append(tableY)
            if tableX.pass.taps == 1 && x.start == 0 && w == input.width {
                textures.append(input) // already the right width
                continue
            }
            guard let output = intermediate(i, planes[i].1, w, input.height),
                  let encoder = begin(commands, output, clear: false),
                  let pipeline = horizontalPipelines[planes[i].1] else { return nil }
            encoder.setRenderPipelineState(pipeline)
            bind(tableX, encoder, at: 0)
            encoder.setFragmentTexture(input, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()
            textures.append(output)
        }

        // The pixel buffer must not return to its pool while the GPU is still reading it.
        commands.addCompletedHandler { _ in withExtendedLifetime((sources, frame)) {} }

        let (m, o) = ColorConversion.yuvToRGB(color)
        var uniforms = Uniforms(
            toRGB: simd_float3x3(SIMD3<Float>(m.columns.0), SIMD3<Float>(m.columns.1), SIMD3<Float>(m.columns.2)),
            offset: SIMD3<Float>(o), rotation: rotation,
            origin: [Int32(layout.x), Int32(layout.y)], shift: shift, isRGB: color.isRGB ? 1 : 0,
            dither: Float(1 / (exp2(Double(min(max(options.displayBits, 6), 10))) - 1)),
            transfer: color.transfer == .pq ? 1 : color.transfer == .hlg ? 2 : 0,
            linear: target.pixelFormat == Self.linearFormat ? 1 : 0,
            sourcePeak: Float(frame.peak), targetPeak: Float(Self.sdrWhite * max(options.headroom, 1)),
            // Deep samples sit at the top of 16 bits.
            sampleScale: deep ? Float(65535 / exp2(16 - Double(color.bitDepth)) / (exp2(Double(color.bitDepth)) - 1)) : 1,
            dolbyVision: frame.dolbyVision == nil ? 0 : 1,
            adjust: [Float(options.adjustments.brightness), Float(options.adjustments.contrast), Float(options.adjustments.saturation), Float(max(options.adjustments.gamma, 0.1))],
            adjusts: options.adjustments == Adjustments() ? 0 : 1)
        // Too large for setFragmentBytes. An unused binding still needs a buffer behind it.
        var vision = frame.dolbyVision ?? XMCDolbyVision()
        guard let pipeline = finalPipelines[target.pixelFormat],
              let visionBuffer = frame.dolbyVision == nil ? emptyVision : device.makeBuffer(bytes: &vision, length: MemoryLayout<XMCDolbyVision>.stride) else { return nil }
        return { encoder in
            encoder.setViewport(MTLViewport(originX: Double(layout.x), originY: Double(layout.y),
                                            width: Double(layout.width), height: Double(layout.height), znear: 0, zfar: 1))
            encoder.setRenderPipelineState(pipeline)
            encoder.setFragmentBuffer(visionBuffer, offset: 0, index: 5)
            self.bind(vertical[0], encoder, at: 0)
            self.bind(vertical.last!, encoder, at: 2)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 4)
            encoder.setFragmentTexture(textures[0], index: 0)
            encoder.setFragmentTexture(textures.last, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
    }

    private func bind(_ table: Table, _ encoder: MTLRenderCommandEncoder, at index: Int) {
        var pass = table.pass
        encoder.setFragmentBytes(&pass, length: MemoryLayout<Pass>.stride, index: index)
        encoder.setFragmentBuffer(table.buffer, offset: 0, index: index + 1)
    }

    /// Weights only change with the window size or the file, so keep the last few.
    private func table(_ axis: ScaleAxis) -> Table? {
        if let hit = tables.first(where: { $0.axis == axis }) { return hit.table }
        let (taps, values) = axis.weights()
        guard let buffer = device.makeBuffer(bytes: values, length: values.count * 4, options: .storageModeShared) else { return nil }
        // Only enlarging with a sharp kernel rings visibly.
        let antiring: Float = axis.ratio < 1 && axis.filter != .bilinear ? 0.8 : 0
        let table = Table(pass: Pass(taps: Int32(taps), antiring: antiring), buffer: buffer)
        tables.append((axis, table))
        if tables.count > 8 { tables.removeFirst() }
        return table
    }

    private func intermediate(_ slot: Int, _ format: MTLPixelFormat, _ width: Int, _ height: Int) -> MTLTexture? {
        if let t = intermediates[slot], t.width == width, t.height == height, t.pixelFormat == format { return t }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private
        intermediates[slot] = device.makeTexture(descriptor: descriptor)
        return intermediates[slot]
    }

    /// A view of the decoder's own memory, not a copy.
    func texture(_ buffer: CVPixelBuffer, _ format: MTLPixelFormat, plane: Int) -> CVMetalTexture? {
        let planar = CVPixelBufferIsPlanar(buffer)
        var texture: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(
            nil, cache, buffer, nil, format,
            planar ? CVPixelBufferGetWidthOfPlane(buffer, plane) : CVPixelBufferGetWidth(buffer),
            planar ? CVPixelBufferGetHeightOfPlane(buffer, plane) : CVPixelBufferGetHeight(buffer),
            plane, &texture)
        return texture
    }
}
