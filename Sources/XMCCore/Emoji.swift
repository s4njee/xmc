import CAss
import CoreGraphics
import CoreText
import Foundation

/// Emoji in subtitles. libass draws one-colour shapes only, so it lays out a square in place of
/// each emoji, in a colour that tells which one it stands for, and the system draws the emoji
/// where the square ended up.
struct EmojiTable {
    private var known: [Character] = []
    private var fonts: [Int: CTFont] = [:]

    /// The marker colours are 0xA75000 to 0xA75FFF, as RGB: 2048 emoji with two colours each, so
    /// that two of the same in a row stay apart.
    static let marker: UInt32 = 0xA750_0000, mask: UInt32 = 0xFFF0_0000
    /// Fills its character cell completely in this font, which every Mac has.
    private static let square = "█", squareFont = "Hiragino Sans"

    static func isEmoji(_ c: Character) -> Bool {
        guard let first = c.unicodeScalars.first else { return false }
        if first.properties.isEmojiPresentation { return !c.unicodeScalars.contains("\u{FE0E}") }
        return first.properties.isEmoji && c.unicodeScalars.dropFirst().contains {
            $0 == "\u{FE0F}" || $0 == "\u{20E3}" || $0.properties.isEmojiModifier
        }
    }

    /// `text` is the last field of an ASS event. `hasBox`: the style puts a box behind the text,
    /// which has to stay.
    mutating func replace(in text: Substring, hasBox: Bool) -> String {
        guard text.contains(where: Self.isEmoji) else { return String(text) }
        var result = "", history = Overrides(), odd = false
        var rest = text
        while let c = rest.first {
            if c == "{", let end = rest.firstIndex(of: "}") {
                history.read(rest[rest.index(after: rest.startIndex)..<end])
                result += rest[...end]
                rest = rest[rest.index(after: end)...]
                continue
            }
            rest = rest.dropFirst()
            guard Self.isEmoji(c), let index = index(of: c) else { result.append(c); continue }
            odd.toggle()
            let rgb = Self.marker >> 8 | UInt32(index * 2 + (odd ? 1 : 0))
            let bgr = String(format: "&H%02X%02X%02X&", rgb & 255, rgb >> 8 & 255, rgb >> 16)
            let parts = hasBox ? ["1", "2"] : ["1", "2", "3", "4"]
            result += "{\\fn" + Self.squareFont + parts.map { "\\\($0)c\(bgr)" }.joined() + "}" + Self.square
            // Back to what the style says, and then whatever the line has changed since.
            result += "{" + history.font + parts.map { "\\\($0)c" }.joined() + history.colours.joined() + "}"
        }
        return result
    }

    private mutating func index(of c: Character) -> Int? {
        if let i = known.firstIndex(of: c) { return i }
        guard known.count < 2048 else { return nil }
        known.append(c)
        return known.count - 1
    }

    struct Place { let emoji: Character; let x, y, width, height: Int; let opacity: Double }

    func places(in images: UnsafeMutablePointer<ASS_Image>?) -> [Place] {
        guard !known.isEmpty else { return [] }
        var found: [Place] = [], next = images
        while let image = next?.pointee {
            next = image.next
            let index = Int((image.color & ~Self.mask) >> 9)
            guard image.type == IMAGE_TYPE_CHARACTER, image.color & Self.mask == Self.marker, index < known.count,
                  let box = Self.visible(image) else { continue }
            found.append(Place(emoji: known[index], x: Int(image.dst_x) + box.x, y: Int(image.dst_y) + box.y,
                               width: box.width, height: box.height, opacity: 1 - Double(image.color & 255) / 255))
        }
        return found
    }

    /// libass pads its bitmaps.
    private static func visible(_ image: ASS_Image) -> (x: Int, y: Int, width: Int, height: Int)? {
        var x0 = Int.max, y0 = Int.max, x1 = -1, y1 = -1
        for y in 0..<Int(image.h) {
            for x in 0..<Int(image.w) where image.bitmap[y * Int(image.stride) + x] > 127 {
                x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
            }
        }
        return x1 < 0 ? nil : (x0, y0, x1 - x0 + 1, y1 - y0 + 1)
    }

    static func frame(_ p: Place) -> CGRect {
        let size = Double(max(p.width, p.height)) // the box leans in italics, so its middle is what counts
        return CGRect(x: Double(p.x) + (Double(p.width) - size) / 2, y: Double(p.y) + (Double(p.height) - size) / 2, width: size, height: size)
    }

    /// Draw into premultiplied BGRA whose top-left corner is at (x, y).
    mutating func draw(_ places: [Place], _ pixels: inout [UInt8], x: Int, y: Int, width: Int, height: Int) {
        guard !places.isEmpty, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return }
        pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(
                data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return }
            for place in places {
                let target = Self.frame(place), size = Int(target.width.rounded())
                let font = fonts[size] ?? CTFontCreateWithName("Apple Color Emoji" as CFString, Double(size) * 0.8, nil)
                if fonts.count > 8 { fonts.removeAll() }
                fonts[size] = font
                let text = NSAttributedString(string: String(place.emoji), attributes: [kCTFontAttributeName as NSAttributedString.Key: font])
                context.textPosition = .zero // the bounds count from here
                let line = CTLineCreateWithAttributedString(text), drawn = CTLineGetImageBounds(line, context)
                guard drawn.width > 0, drawn.height > 0 else { continue }
                let scale = target.width / max(drawn.width, drawn.height)
                context.saveGState()
                context.setAlpha(place.opacity)
                // Core Graphics counts from the bottom.
                context.translateBy(x: target.midX - Double(x), y: Double(height) - (target.midY - Double(y)))
                context.scaleBy(x: scale, y: scale)
                context.textPosition = CGPoint(x: -drawn.midX, y: -drawn.midY)
                CTLineDraw(line, context)
                context.restoreGState()
            }
        }
    }
}

/// The font and colour tags in force at a point in an ASS line, so that they can be repeated.
private struct Overrides {
    var font = "\\fn"
    var colours: [String] = []

    mutating func read(_ block: Substring) {
        for tag in Self.tags(block) {
            if tag.hasPrefix("fn") {
                font = "\\" + tag
            } else if tag.hasPrefix("r"), !tag.hasPrefix("rnd") {
                self = Overrides()
            } else if Self.isColour(tag) {
                colours.append("\\" + tag)
            } else if tag.hasPrefix("t("), let first = tag.firstIndex(of: "\\") {
                // An animation: only its colours, because repeating the rest would apply it twice.
                let inner = Self.tags(tag[first...].hasSuffix(")") ? tag[first...].dropLast() : tag[first...]).filter(Self.isColour)
                if !inner.isEmpty { colours.append("\\" + tag[..<first] + inner.map { "\\" + $0 }.joined() + ")") }
            }
        }
    }

    private static func isColour(_ tag: Substring) -> Bool {
        let name = tag.first.map { "1234".contains($0) } == true ? tag.dropFirst() : tag
        guard name.first == "c" else { return false }
        return name.count == 1 || name.dropFirst().first.map { "&H".contains($0) } == true
    }

    /// Split at backslashes that are not inside brackets.
    private static func tags(_ block: Substring) -> [Substring] {
        var found: [Substring] = [], start: Substring.Index?, depth = 0
        for i in block.indices {
            switch block[i] {
            case "(": depth += 1
            case ")": depth -= 1
            case "\\" where depth <= 0:
                if let start { found.append(block[start..<i]) }
                start = block.index(after: i)
            default: break
            }
        }
        if let start { found.append(block[start...]) }
        return found
    }
}
