// swift-tools-version: 5.9
import Foundation
import PackageDescription

// FFmpeg comes from Vendor/ffmpeg (our LGPL build, scripts/build-ffmpeg.sh) when it
// exists. Otherwise fall back to Homebrew, which is a GPL build: development only.
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let vendored = root + "/Vendor/ffmpeg"
let ffmpeg = FileManager.default.fileExists(atPath: vendored + "/lib/libavformat.dylib")
    ? vendored
    : (ProcessInfo.processInfo.environment["XMC_FFMPEG_PREFIX"] ?? "/opt/homebrew/opt/ffmpeg")

// libass and its dependencies: Vendor/libass (scripts/bundle-libass.sh) or Homebrew's.
let libass = FileManager.default.fileExists(atPath: root + "/Vendor/libass/lib/libass.dylib")
    ? root + "/Vendor/libass" : "/opt/homebrew/opt/libass"

let cHeaders: [CSetting] = [.unsafeFlags(["-I\(ffmpeg)/include"])]
let swiftHeaders: [SwiftSetting] = [.unsafeFlags(["-Xcc", "-I\(ffmpeg)/include", "-Xcc", "-I\(libass)/include"])]
let ffmpegLink: [LinkerSetting] = [
    .unsafeFlags(["-L\(ffmpeg)/lib", "-Xlinker", "-rpath", "-Xlinker", "\(ffmpeg)/lib"]),
    .linkedLibrary("avfilter"), .linkedLibrary("avformat"), .linkedLibrary("avcodec"), .linkedLibrary("avutil"),
    .linkedLibrary("swscale"), .linkedLibrary("swresample"),
    .linkedFramework("CoreVideo"),
]

let package = Package(
    name: "xmc",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "xmc", targets: ["XMCApp"]),
        .executable(name: "XMCDecoder", targets: ["XMCDecoder"]),
        .library(name: "XMC", targets: ["XMCCore", "XMCRender"]),
        .library(name: "XMCEmbed", type: .dynamic, targets: ["XMCEmbed", "CXMC"]), // C interface
    ],
    targets: [
        .target(name: "CFFmpeg", cSettings: cHeaders, linkerSettings: ffmpegLink),
        .target(name: "CAudioRing"),
        .target(name: "CAss", cSettings: [.unsafeFlags(["-I\(libass)/include"])], linkerSettings: [
            .unsafeFlags(["-L\(libass)/lib", "-Xlinker", "-rpath", "-Xlinker", "\(libass)/lib"]), .linkedLibrary("ass"),
        ]),
        .target(name: "XMCCore", dependencies: ["CFFmpeg", "CAudioRing", "CAss"], swiftSettings: swiftHeaders),
        .target(name: "XMCRender", dependencies: ["XMCCore", "CFFmpeg"], swiftSettings: swiftHeaders),
        .executableTarget(name: "XMCApp", dependencies: ["XMCCore", "XMCRender"], swiftSettings: swiftHeaders),
        // The sandboxed service inside the app.
        .executableTarget(name: "XMCDecoder", dependencies: ["XMCCore"], swiftSettings: swiftHeaders),
        .target(name: "CXMC"),
        .target(name: "XMCEmbed", dependencies: ["CXMC", "XMCCore", "XMCRender"], swiftSettings: swiftHeaders),
        .executableTarget(name: "MiniPlayer", dependencies: ["XMCCore", "XMCRender"], path: "Examples/MiniPlayer", swiftSettings: swiftHeaders),
        .testTarget(name: "XMCCoreTests", dependencies: ["XMCCore", "CAudioRing"], swiftSettings: swiftHeaders),
        .executableTarget(name: "XMCFuzz", dependencies: ["XMCCore"], swiftSettings: swiftHeaders),
        .testTarget(name: "XMCAppTests", dependencies: ["XMCApp"], swiftSettings: swiftHeaders),
        .testTarget(name: "XMCRenderTests", dependencies: ["XMCRender", "XMCCore", "CFFmpeg"], swiftSettings: swiftHeaders),
    ]
)
