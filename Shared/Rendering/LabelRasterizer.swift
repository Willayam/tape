import SwiftUI

/// A one-bit image of the label. `width` runs along the tape, `height` across it.
struct LabelBitmap: Equatable {
    let width: Int
    let height: Int
    /// Row-major, top row first. `true` means the head burns a dot.
    let ink: [Bool]

    subscript(x: Int, y: Int) -> Bool { ink[y * width + x] }

    var lengthMM: Double { Double(width) / LabelDesign.dotsPerMM }

    /// Ink in `color`, everything else transparent, for drawing on a picture of the tape.
    func image(ink color: (r: UInt8, g: UInt8, b: UInt8)) -> CGImage? {
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        for i in 0..<ink.count where ink[i] {
            rgba[i * 4] = color.r
            rgba[i * 4 + 1] = color.g
            rgba[i * 4 + 2] = color.b
            rgba[i * 4 + 3] = 255
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )
    }
}

@MainActor
enum LabelRasterizer {
    private static var cache: [LabelDesign: LabelBitmap] = [:]

    static func bitmap(for design: LabelDesign) -> LabelBitmap {
        let key = design.renderKey
        if let hit = cache[key] { return hit }
        let bitmap = render(design)
        if cache.count > 300 { cache.removeAll() }
        cache[key] = bitmap
        return bitmap
    }

    private static func render(_ design: LabelDesign) -> LabelBitmap {
        let height = design.tape.printableDots
        let renderer = ImageRenderer(content: LabelCanvas(design: design, layout: layout(for: design)))
        renderer.scale = 1
        guard let image = renderer.cgImage, image.width > 0 else {
            return LabelBitmap(width: 1, height: height, ink: Array(repeating: false, count: height))
        }
        return LabelBitmap(width: image.width, height: height, ink: threshold(image, height: height))
    }

    /// Sets the lines as one block: a fixed distance from each line to the next, room for "p" tails
    /// and ascenders between them, and the block's ink filling the band edge to edge.
    /// Fit is the largest size this text's own ink allows. A set point size is capped at `matchSize`,
    /// where every line also holds `envelope`, so a size that prints on one label prints on all.
    static func layout(for design: LabelDesign) -> LabelCanvas.Layout {
        let slots = LabelCanvas.Slots(design)
        guard !slots.lines.isEmpty else {
            let size = slots.lineHeight * 0.8
            return LabelCanvas.Layout(fontSize: size, fitSize: size, matchSize: size, offsets: [])
        }
        let padded = slots.lines.map { $0 + [.text(envelope)] }
        // One dot of clearance at each edge absorbs the renderer snapping lines to whole dots.
        let room = slots.height - slots.inset * 2 - 2
        let fit = largestSize(slots.lines, design: design, gap: slots.gap, room: room)
        let match = largestSize(padded, design: design, gap: slots.gap, room: room)
        let fontSize = design.pointSize.map { min($0 * LabelDesign.dotsPerPoint, match) } ?? fit
        // A set size centers the padded block, so every label at that size shares its baselines.
        let placed = design.pointSize == nil ? slots.lines : padded
        let centers = block(design, fontSize: fontSize, gap: slots.gap).centers(
            placed.map { ink(of: $0, design: design, fontSize: fontSize) }, fontSize: fontSize, middle: slots.height / 2)
        return LabelCanvas.Layout(
            fontSize: fontSize,
            fitSize: fit,
            matchSize: match,
            offsets: centers.indices.map { centers[$0] - slots.center(of: $0) }
        )
    }

    /// Some fonts, such as New York, change shape with size, so each estimate is measured again
    /// at the size it gave. Three rounds settle within a fraction of a dot.
    private static func largestSize(_ lines: [LabelLine], design: LabelDesign, gap: CGFloat, room: CGFloat) -> CGFloat {
        var size = referenceSize
        for _ in 0..<3 {
            let inks = lines.map { ink(of: $0, design: design, fontSize: size) }
            size = block(design, fontSize: size, gap: gap).largestSize(inks, room: room)
        }
        return size
    }

    private static func block(_ design: LabelDesign, fontSize: CGFloat, gap: CGFloat) -> Block {
        let pitch = ink(of: [.text(lineEnvelope)], design: design, fontSize: fontSize).height / referenceSize
        return Block(pitch: pitch, gap: gap)
    }

    /// Lines stacked at a fixed pitch: a descender, a gap and an ascender from one line to the next.
    private struct Block {
        /// Ascender top to descender bottom, per point of font size.
        let pitch: CGFloat
        let gap: CGFloat

        func step(_ fontSize: CGFloat) -> CGFloat { pitch * fontSize + gap }

        /// Top and bottom of all the ink, relative to the middle of the first line.
        func extent(_ inks: [Ink], fontSize: CGFloat) -> (top: CGFloat, bottom: CGFloat) {
            let scale = fontSize / referenceSize
            let tops = inks.indices.map { CGFloat($0) * step(fontSize) + inks[$0].top * scale }
            let bottoms = inks.indices.map { CGFloat($0) * step(fontSize) + inks[$0].bottom * scale }
            return (tops.min()!, bottoms.max()!)
        }

        /// The ink grows with the font size, so a bisection finds the largest size that fits.
        func largestSize(_ inks: [Ink], room: CGFloat) -> CGFloat {
            var low: CGFloat = 0, high: CGFloat = 400
            for _ in 0..<40 {
                let size = (low + high) / 2
                let ink = extent(inks, fontSize: size)
                if ink.bottom - ink.top <= room { low = size } else { high = size }
            }
            return low
        }

        /// Where each line's layout box is centered so the block's ink is centered on `middle`.
        func centers(_ inks: [Ink], fontSize: CGFloat, middle: CGFloat) -> [CGFloat] {
            let ink = extent(inks, fontSize: fontSize)
            let first = middle - (ink.top + ink.bottom) / 2
            return inks.indices.map { first + CGFloat($0) * step(fontSize) }
        }
    }

    private struct Ink {
        /// Top and bottom of the drawn pixels, scaled to `referenceSize`, relative to the middle of the line's layout box.
        let top: CGFloat
        let bottom: CGFloat

        var height: CGFloat { bottom - top }
    }

    nonisolated private static let referenceSize: CGFloat = 200
    /// The tallest capital and accents, the ascenders and the descenders a label is likely to use.
    private static let envelope = " ÅÄÖÉHdlgjpqyåäö"
    /// Sets the pitch between lines. Accents on capitals are left out: they rarely sit under a "p".
    private static let lineEnvelope = "Hdlgjpqy"
    private static var inkCache: [String: Ink] = [:]

    /// Renders a line at `fontSize`, magnified to `referenceSize`, and finds the rows that hold ink.
    /// The result is in pixels of that magnified image, so it scales linearly to sizes near `fontSize`.
    private static func ink(of line: LabelLine, design: LabelDesign, fontSize: CGFloat) -> Ink {
        let size = max(1, (fontSize * 4).rounded() / 4)
        let key = "\(line)|\(design.font.rawValue)|\(design.weight.rawValue)|\(size)"
        if let hit = inkCache[key] { return hit }
        let renderer = ImageRenderer(content:
            LabelCanvas.line(line, design: design, fontSize: size)
                .padding(size / 2)
                .foregroundStyle(.black)
                .environment(\.colorScheme, .light)
        )
        renderer.scale = referenceSize / size
        var result = Ink(top: -referenceSize * 0.6, bottom: referenceSize * 0.6)
        if let image = renderer.cgImage {
            let rows = threshold(image, height: image.height)
            let width = image.width
            let inked = (0..<image.height).filter { y in rows[(y * width)..<((y + 1) * width)].contains(true) }
            if let top = inked.first, let bottom = inked.last {
                let middle = CGFloat(image.height) / 2
                result = Ink(top: CGFloat(top) - middle, bottom: CGFloat(bottom + 1) - middle)
            }
        }
        if inkCache.count > 500 { inkCache.removeAll() }
        inkCache[key] = result
        return result
    }

    /// Flattens the image onto white and marks pixels darker than mid-gray as ink.
    private static func threshold(_ image: CGImage, height: Int) -> [Bool] {
        let width = image.width
        var gray = [UInt8](repeating: 255, count: width * height)
        gray.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return }
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            // Pin the image's top edge to the top row in case the renderer rounds the height.
            context.draw(image, in: CGRect(x: 0, y: height - image.height, width: width, height: image.height))
        }
        return gray.map { $0 < 128 }
    }
}
