import Foundation

/// Resampling filters. Wider kernels are sharper and alias less, at some GPU cost.
public enum ScalingFilter: String, CaseIterable, Sendable {
    case bilinear, bicubic, lanczos

    var radius: Double {
        switch self {
        case .bilinear: 1
        case .bicubic: 2
        case .lanczos: 3
        }
    }

    func weight(_ x: Double) -> Double {
        let x = abs(x)
        guard x < radius else { return 0 }
        switch self {
        case .bilinear: return 1 - x
        case .bicubic: // Catmull-Rom
            return x < 1 ? (1.5 * x - 2.5) * x * x + 1 : ((-0.5 * x + 2.5) * x - 4) * x + 2
        case .lanczos:
            guard x > 1e-9 else { return 1 }
            let p = Double.pi * x
            return radius * sin(p) * sin(p / radius) / (p * p)
        }
    }
}

/// Resampling along one axis: which source texels make up each output pixel, and how much of each.
struct ScaleAxis: Equatable {
    /// Visible part of the source, in luma pixels.
    var start: Double
    var length: Double
    /// Output pixels.
    var output: Int
    /// log2 subsampling and sample position of this plane (0 and 0 for luma).
    var shift = 0
    var site = 0.0
    var filter = ScalingFilter.lanczos

    /// Source texels per output pixel, in this plane.
    var ratio: Double { length / Double(max(output, 1)) / Double(1 << shift) }

    /// For each output pixel: the index of the first texel, then `taps` weights that add up to 1.
    func weights() -> (taps: Int, table: [Float]) {
        let scale = Double(1 << shift), step = length / Double(output)
        func centre(_ i: Int) -> Double { (start + (Double(i) + 0.5) * step - 0.5 - site) / scale }

        // One texel per pixel, exactly aligned: nothing to filter.
        let first = centre(0)
        if abs(ratio - 1) < 1e-9, abs(first - first.rounded()) < 1e-6 {
            return (1, (0..<output).flatMap { [Float(centre($0).rounded()), 1] })
        }
        // Stretching the kernel over all the texels a pixel covers is what prevents aliasing.
        let stretch = max(1, ratio)
        let support = filter.radius * stretch
        let taps = min(Int((support * 2).rounded(.up)), 128)
        var table = [Float]()
        table.reserveCapacity(output * (taps + 1))
        for i in 0..<output {
            let c = centre(i)
            let from = Int((c - Double(taps) / 2).rounded(.down)) + 1
            let raw = (0..<taps).map { filter.weight((Double(from + $0) - c) / stretch) }
            let total = raw.reduce(0, +)
            table.append(Float(from))
            table.append(contentsOf: raw.map { Float($0 / total) })
        }
        return (taps, table)
    }
}

/// How the picture is placed in the view.
public struct Placement: Equatable, Sendable {
    /// Fill the view and cut off what sticks out, instead of adding black bars.
    public var fill = false
    /// Extra magnification around the centre.
    public var zoom = 1.0
    /// Show only the middle of the picture, in this shape (width / height). For films with black
    /// bars in the picture itself. Nil shows everything.
    public var crop: Double?
    public init() {}

    struct Layout: Equatable {
        /// Destination rectangle in the view, whole pixels.
        var x = 0, y = 0, width = 0, height = 0
        /// Visible part of the picture as displayed (after rotation), 0...1.
        var cropX = 0.0, cropY = 0.0, cropWidth = 1.0, cropHeight = 1.0
    }

    func layout(pictureWidth: Double, pictureHeight: Double, viewWidth: Int, viewHeight: Int) -> Layout? {
        guard pictureWidth > 0, pictureHeight > 0, viewWidth > 0, viewHeight > 0 else { return nil }
        let shape = pictureWidth / pictureHeight, wanted = crop.map { min(max($0, 0.1), 10) } ?? shape
        let keptX = min(1, wanted / shape), keptY = min(1, shape / wanted)
        let fits = (Double(viewWidth) / (pictureWidth * keptX), Double(viewHeight) / (pictureHeight * keptY))
        let scale = (fill ? max(fits.0, fits.1) : min(fits.0, fits.1)) * max(zoom, 0.1)
        func axis(_ picture: Double, _ view: Int) -> (at: Int, size: Int, crop: Double, part: Double) {
            let full = picture * scale
            if full <= Double(view) + 0.5 {
                let size = max(1, min(view, Int(full.rounded())))
                return ((view - size) / 2, size, 0, 1)
            }
            let part = Double(view) / full
            return (0, view, (1 - part) / 2, part)
        }
        let h = axis(pictureWidth * keptX, viewWidth), v = axis(pictureHeight * keptY, viewHeight)
        return Layout(x: h.at, y: v.at, width: h.size, height: v.size,
                      cropX: (1 - keptX) / 2 + keptX * h.crop, cropY: (1 - keptY) / 2 + keptY * v.crop,
                      cropWidth: keptX * h.part, cropHeight: keptY * v.part)
    }
}
