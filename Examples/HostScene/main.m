// Video inside another program's Metal scene, through the C interface: plays FILE into an
// offscreen texture for two seconds and shows it on a tilted rectangle in a scene of its own.
// Usage: HostScene FILE OUT.png
#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include "xmc.h"

static NSString *const source = @"#include <metal_stdlib>\nusing namespace metal;"
    "struct V { float4 at [[position]]; float2 uv; };"
    "vertex V v(uint i [[vertex_id]]) { float2 uv = float2(i & 1, i >> 1); float2 p = uv * 1.4 - 0.7; return { float4(p.x + p.y * 0.2, -p.y + p.x * 0.2, 0, 1), uv }; }"
    "fragment float4 f(V in [[stage_in]], texture2d<float> t [[texture(0)]]) { return t.sample(sampler(filter::linear), in.uv); }";

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 3) return 2;
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        id<MTLCommandQueue> queue = [device newCommandQueue];
        id<MTLLibrary> library = [device newLibraryWithSource:source options:nil error:nil];
        MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = [library newFunctionWithName:@"v"];
        d.fragmentFunction = [library newFunctionWithName:@"f"];
        d.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        id<MTLRenderPipelineState> pipeline = [device newRenderPipelineStateWithDescriptor:d error:nil];
        MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGR10A2Unorm width:1280 height:720 mipmapped:NO];
        t.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        id<MTLTexture> video = [device newTextureWithDescriptor:t];
        t.pixelFormat = MTLPixelFormatBGRA8Unorm;
        id<MTLTexture> scene = [device newTextureWithDescriptor:t];

        xmc_player *player = xmc_create(argv[1], (__bridge void *)device);
        xmc_set_volume(player, 0);
        int pictures = 0;
        for (double end = CACurrentMediaTime() + 5; CACurrentMediaTime() < end && xmc_get_time(player) < 2 && xmc_get_state(player) != XMC_FAILED;) {
            id<MTLCommandBuffer> commands = [queue commandBuffer];
            if (xmc_render(player, (__bridge void *)commands, (__bridge void *)video, CACurrentMediaTime())) pictures++;
            MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor new];
            pass.colorAttachments[0].texture = scene;
            pass.colorAttachments[0].loadAction = MTLLoadActionClear;
            pass.colorAttachments[0].clearColor = MTLClearColorMake(0.1, 0.2, 0.4, 1);
            pass.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
            [encoder setRenderPipelineState:pipeline];
            [encoder setFragmentTexture:video atIndex:0];
            [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            [encoder endEncoding];
            [commands commit];
            [commands waitUntilCompleted];
            usleep(10000);
        }
        double width = 0, height = 0;
        xmc_get_size(player, &width, &height);
        printf("api %d, state %d, time %.2f of %.2f s, %.0fx%.0f, drew %d times\n", xmc_api_version(), xmc_get_state(player),
               xmc_get_time(player), xmc_get_duration(player), width, height, pictures);
        NSBitmapImageRep *image = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:1280 pixelsHigh:720 bitsPerSample:8 samplesPerPixel:4
            hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:5120 bitsPerPixel:32];
        unsigned char *bytes = image.bitmapData;
        [scene getBytes:bytes bytesPerRow:5120 fromRegion:MTLRegionMake2D(0, 0, 1280, 720) mipmapLevel:0];
        for (int i = 0; i < 1280 * 720 * 4; i += 4) { unsigned char blue = bytes[i]; bytes[i] = bytes[i + 2]; bytes[i + 2] = blue; bytes[i + 3] = 255; }
        [[image representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:@(argv[2]) atomically:YES];
        xmc_destroy(player);
        return pictures > 0 ? 0 : 1;
    }
}
