// Draws the app icon. Usage: swift scripts/make-icon.swift OUT.icns
import AppKit

let out = URL(fileURLWithPath: CommandLine.arguments[1])
let set = FileManager.default.temporaryDirectory.appendingPathComponent("xmc-\(UUID().uuidString).iconset")
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: set) }

func draw(_ pixels: Int) -> Data {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
                                  hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    let s = CGFloat(pixels) / 1024
    let plate = NSBezierPath(roundedRect: NSRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s), xRadius: 185 * s, yRadius: 185 * s)
    NSGradient(starting: NSColor(red: 0.16, green: 0.17, blue: 0.24, alpha: 1), ending: NSColor(red: 0.05, green: 0.05, blue: 0.09, alpha: 1))!.draw(in: plate, angle: -90)
    // A play triangle cut into three strips, like the planes of a video frame.
    let triangle = NSBezierPath()
    triangle.move(to: NSPoint(x: 390 * s, y: 730 * s))
    triangle.line(to: NSPoint(x: 730 * s, y: 512 * s))
    triangle.line(to: NSPoint(x: 390 * s, y: 294 * s))
    triangle.close()
    triangle.lineJoinStyle = .round
    triangle.addClip()
    for (i, color) in [NSColor(red: 1, green: 0.42, blue: 0.35, alpha: 1), NSColor(red: 0.98, green: 0.78, blue: 0.35, alpha: 1), NSColor(red: 0.35, green: 0.75, blue: 0.95, alpha: 1)].enumerated() {
        color.setFill()
        NSRect(x: 390 * s, y: (294 + 145.4 * CGFloat(2 - i)) * s, width: 340 * s, height: 134 * s).fill()
    }
    return bitmap.representation(using: .png, properties: [:])!
}
for size in [16, 32, 128, 256, 512] {
    try draw(size).write(to: set.appendingPathComponent("icon_\(size)x\(size).png"))
    try draw(size * 2).write(to: set.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
let tool = Process()
tool.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
tool.arguments = ["-c", "icns", set.path, "-o", out.path]
try tool.run()
tool.waitUntilExit()
exit(tool.terminationStatus)
