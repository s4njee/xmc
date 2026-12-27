import Foundation
import Metal

/// Picture controls. All neutral by default.
public struct Adjustments: Equatable, Codable, Sendable {
    /// -0.5...0.5, added.
    public var brightness = 0.0
    /// 0...2, around middle grey.
    public var contrast = 1.0
    /// 0 is black and white, 1 unchanged.
    public var saturation = 1.0
    /// Above 1 lifts the shadows.
    public var gamma = 1.0
    public init() {}
}

/// A Metal function of the user's own that runs on the finished picture, before subtitles.
public final class UserShader: Equatable, @unchecked Sendable {
    let pipelines: [MTLPixelFormat: MTLRenderPipelineState]
    public let name: String

    public init(source: String, name: String, device: MTLDevice) throws {
        self.name = name
        let library: MTLLibrary
        do { library = try device.makeLibrary(source: Self.before + "#line 1\n" + source + Self.after, options: nil) } catch {
            throw RenderError(message: error.localizedDescription)
        }
        pipelines = try Dictionary(uniqueKeysWithValues: [VideoRenderer.outputFormat, VideoRenderer.linearFormat].map { format in
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "xmc_vertex")
            descriptor.fragmentFunction = library.makeFunction(name: "xmc_fragment")
            descriptor.colorAttachments[0].pixelFormat = format
            return (format, try device.makeRenderPipelineState(descriptor: descriptor))
        })
    }

    public convenience init(contentsOf url: URL, device: MTLDevice) throws {
        try self.init(source: String(contentsOf: url, encoding: .utf8), name: url.lastPathComponent, device: device)
    }

    public static func == (a: UserShader, b: UserShader) -> Bool { a === b }

    private static let before = """
    #include <metal_stdlib>
    using namespace metal;
    struct Picture {
        texture2d<float> texture;
        float2 at;
        float2 size;
        float time;
        float4 pixel(float x, float y) const {
            constexpr sampler s(coord::pixel, filter::linear, address::clamp_to_edge);
            return texture.sample(s, at + float2(x, y));
        }
    };

    """
    private static let after = """

    vertex float4 xmc_vertex(uint id [[vertex_id]]) { return float4(float2((id << 1) & 2, id & 2) * 2 - 1, 0, 1); }
    fragment float4 xmc_fragment(float4 position [[position]], constant float &time [[buffer(0)]], texture2d<float> picture [[texture(0)]]) {
        Picture p = { picture, position.xy, float2(picture.get_width(), picture.get_height()), time };
        return float4(picture_shader(p).rgb, 1);
    }
    """
}
