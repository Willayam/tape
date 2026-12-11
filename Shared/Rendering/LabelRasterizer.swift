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

    /// Sets the lines as one block whose ink fills the band edge to edge.
    /// Fit is the largest size this text allows, with each row as close to the next as its own letters
    /// permit. A set point size is capped at `matchSize`, where every line also holds `envelope` and rows
    /// sit at a fixed pitch, so a size that prints on one label prints the same on all.
    static func layout(for design: LabelDesign) -> LabelCanvas.Layout {
        let slots = LabelCanvas.Slots(design)
        guard !slots.lines.isEmpty else {
            let size = slots.lineHeight * 0.8
            return LabelCanvas.Layout(fontSize: size, fitSize: size, matchSize: size, offsets: [])
        }
        // One dot of clearance at each edge absorbs the renderer snapping lines to whole dots.
        let room = slots.height - slots.inset * 2 - 2
        let fitting = { size in fittingBlock(slots.lines, design: design, fontSize: size, gap: slots.gap) }
        let matching = { size in matchingBlock(slots.lines, design: design, fontSize: size, gap: slots.gap) }
        let fit = largestSize(room: room, block: fitting)
        let match = largestSize(room: room, block: matching)
        let fontSize = design.pointSize.map { min($0 * LabelDesign.dotsPerPoint, match) } ?? fit
        let block = design.pointSize == nil ? fitting(fontSize) : matching(fontSize)
        let centers = block.centers(fontSize: fontSize, middle: slots.height / 2)
        return LabelCanvas.Layout(
            fontSize: fontSize,
            fitSize: fit,
            matchSize: match,
            offsets: centers.indices.map { centers[$0] - slots.center(of: $0) }
        )
    }

    /// Fit: each row sits `gap` below the lowest ink of the row above, so "Svart" over "Peppar"
    /// keeps no room for tails that aren't there.
    private static func fittingBlock(_ lines: [LabelLine], design: LabelDesign, fontSize: CGFloat, gap: CGFloat) -> Block {
        let inks = lines.map { ink(of: $0, design: design, fontSize: fontSize) }
        return Block(inks: inks, spacing: inks, gap: gap)
    }

    /// A set size: every row is spaced as if it had ascenders and descenders, and the block is
    /// centered as if every row held `envelope`, so labels at one size share their baselines.
    private static func matchingBlock(_ lines: [LabelLine], design: LabelDesign, fontSize: CGFloat, gap: CGFloat) -> Block {
        let pitch = ink(of: [.text(lineEnvelope)], design: design, fontSize: fontSize)
        return Block(
            inks: lines.map { ink(of: $0 + [.text(envelope)], design: design, fontSize: fontSize) },
            spacing: Array(repeating: pitch, count: lines.count),
            gap: gap
        )
    }

    /// Some fonts, such as New York, change shape with size, so each estimate is measured again
    /// at the size it gave. Three rounds settle within a fraction of a dot.
    private static func largestSize(room: CGFloat, block: (CGFloat) -> Block) -> CGFloat {
        var size = referenceSize
        for _ in 0..<3 { size = block(size).largestSize(room: room) }
        return size
    }

    /// Lines stacked so the bottom of one row's `spacing` ink sits `gap` above the top of the next.
    private struct Block {
        /// The ink that has to fit the band.
        let inks: [Ink]
        /// The ink that neighbouring rows must not overlap.
        let spacing: [Ink]
        let gap: CGFloat

        /// The middle of each line's layout box, relative to the first.
        func offsets(fontSize: CGFloat) -> [CGFloat] {
            let scale = fontSize / referenceSize
            var result: [CGFloat] = [0]
            for i in inks.indices.dropFirst() {
                result.append(result[i - 1] + (spacing[i - 1].bottom - spacing[i].top) * scale + gap)
            }
            return result
        }

        /// Top and bottom of all the ink, relative to the middle of the first line.
        func extent(fontSize: CGFloat) -> (top: CGFloat, bottom: CGFloat) {
            let scale = fontSize / referenceSize
            let offsets = offsets(fontSize: fontSize)
            let tops = inks.indices.map { offsets[$0] + inks[$0].top * scale }
            let bottoms = inks.indices.map { offsets[$0] + inks[$0].bottom * scale }
            return (tops.min()!, bottoms.max()!)
        }

        /// The ink grows with the font size, so a bisection finds the largest size that fits.
        func largestSize(room: CGFloat) -> CGFloat {
            var low: CGFloat = 0, high: CGFloat = 400
            for _ in 0..<40 {
                let size = (low + high) / 2
                let ink = extent(fontSize: size)
                if ink.bottom - ink.top <= room { low = size } else { high = size }
            }
            return low
        }

        /// Where each line's layout box is centered so the block's ink is centered on `middle`.
        func centers(fontSize: CGFloat, middle: CGFloat) -> [CGFloat] {
            let ink = extent(fontSize: fontSize)
            let first = middle - (ink.top + ink.bottom) / 2
            return offsets(fontSize: fontSize).map { first + $0 }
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
