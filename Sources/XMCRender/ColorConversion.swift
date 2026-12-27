import Foundation
import simd
import XMCCore

/// Turns stream colour metadata into the constants the shader needs. Pure maths, no GPU.
enum ColorConversion {
    static func lumaWeights(_ matrix: ColorInfo.Matrix) -> (r: Double, b: Double) {
        switch matrix {
        case .bt601: return (0.299, 0.114)
        case .bt709: return (0.2126, 0.0722)
        case .bt2020: return (0.2627, 0.0593)
        case .smpte240m: return (0.212, 0.087)
        case .fcc: return (0.30, 0.11)
        }
    }

    /// rgb = matrix * (y, cb, cr) + offset, where the inputs are normalised texture samples.
    static func yuvToRGB(_ color: ColorInfo) -> (matrix: simd_double3x3, offset: SIMD3<Double>) {
        // Sample -> code value. Deeper formats are MSB-aligned in 16-bit textures.
        let depth = Double(color.bitDepth)
        let toCode = color.bitDepth <= 8 ? 255.0 : 65535.0 / exp2(16 - depth)
        let unit = exp2(depth - 8) // one 8-bit code step at this depth
        let maxCode = exp2(depth) - 1

        let yScale = color.fullRange ? toCode / maxCode : toCode / (219 * unit)
        let cScale = color.fullRange ? toCode / maxCode : toCode / (224 * unit)
        let yZero = (color.fullRange ? 0 : 16 * unit) / toCode
        let cZero = 128 * unit / toCode

        let (kr, kb) = lumaWeights(color.matrix)
        let kg = 1 - kr - kb
        let matrix = simd_double3x3(columns: (
            SIMD3(1, 1, 1) * yScale,
            SIMD3(0, -2 * kb * (1 - kb) / kg, 2 * (1 - kb)) * cScale,
            SIMD3(2 * (1 - kr), -2 * kr * (1 - kr) / kg, 0) * cScale))
        return (matrix, -(matrix * SIMD3(yZero, cZero, cZero)))
    }
}
