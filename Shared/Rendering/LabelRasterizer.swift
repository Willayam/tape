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

    static func bitmap(for design: LabelDesign) -> LabelBitmap? {
        let key = design.renderKey
        if let hit = cache[key] { return hit }
        let layout = layout(for: design)
        guard layout.fits else { return nil }
        let bitmap = render(design, layout: layout)
        if cache.count > 300 { cache.removeAll() }
        cache[key] = bitmap
        return bitmap
    }

    private static func render(_ design: LabelDesign, layout: LabelCanvas.Layout) -> LabelBitmap {
        let height = design.tape.printableDots
        let renderer = ImageRenderer(content: LabelCanvas(design: design, layout: layout))
        renderer.scale = 1
        guard let image = renderer.cgImage, image.width > 0 else {
            return LabelBitmap(width: 1, height: height, ink: Array(repeating: false, count: height))
        }
        return LabelBitmap(width: image.width, height: height, ink: threshold(image, height: height))
    }

    static func layout(for design: LabelDesign) -> LabelCanvas.Layout {
        let slots = LabelCanvas.Slots(design)
        guard !slots.lines.isEmpty else {
            let size = slots.lineHeight * 0.8
            return LabelCanvas.Layout(fontSize: size, fitSize: size, offsets: [])
        }
        // One dot of clearance at each edge absorbs the renderer snapping lines to whole dots.
        let room = slots.height - slots.inset * 2 - 2
        let block = { (size: CGFloat) in
            Block(inks: slots.lines.map { ink(of: $0, design: design, fontSize: size) }, gap: slots.gap)
        }
        let fit = largestSize(room: room, block: block)
        let fontSize = design.pointSize.map { $0 * LabelDesign.dotsPerPoint } ?? fit
        if let size = design.pointSize, !LabelDesign.pointSizeRange.contains(size) || fontSize > fit {
            return LabelCanvas.Layout(fontSize: fontSize, fitSize: fit, offsets: [], fits: false)
        }
        let descent = design.pointSize != nil && slots.lines.count > 1
            ? ink(of: [.text("g")], design: design, fontSize: fontSize).bottom
            : nil
        let centers = block(fontSize).centers(fontSize: fontSize, middle: slots.height / 2,
                                              room: room, reservingDescent: descent)
        return LabelCanvas.Layout(
            fontSize: fontSize,
            fitSize: fit,
            offsets: centers.indices.map { centers[$0] - slots.center(of: $0) }
        )
    }

    /// Some fonts, such as New York, change shape with size, so each estimate is measured again
    /// at the size it gave. Three rounds settle within a fraction of a dot.
    private static func largestSize(room: CGFloat, block: (CGFloat) -> Block) -> CGFloat {
        var size = referenceSize
        for _ in 0..<3 { size = block(size).largestSize(room: room) }
        return size
    }

    /// Lines stacked so the bottom of one row's ink sits `gap` above the top of the next,
    /// so "Svart" over "Peppar" keeps no room for tails that aren't there.
    private struct Block {
        let inks: [Ink]
        let gap: CGFloat

        /// The middle of each line's layout box, relative to the first.
        func offsets(fontSize: CGFloat) -> [CGFloat] {
            let scale = fontSize / referenceSize
            var result: [CGFloat] = [0]
            for i in inks.indices.dropFirst() {
                result.append(result[i - 1] + (inks[i - 1].bottom - inks[i].top) * scale + gap)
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

        func centers(fontSize: CGFloat, middle: CGFloat, room: CGFloat, reservingDescent descent: CGFloat?) -> [CGFloat] {
            let ink = extent(fontSize: fontSize)
            var first = middle - (ink.top + ink.bottom) / 2
            if let descent, let last = inks.last {
                let missingDescent = max(0, descent - last.bottom) * fontSize / referenceSize
                let spareHeight = max(0, room - (ink.bottom - ink.top))
                first -= min(missingDescent, spareHeight) / 2
            }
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
