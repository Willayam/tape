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
        let layout = LabelCanvas.Layout(design)
        guard let rows = rows(for: design, layout: layout) else { return nil }
        let bitmap = render(LabelCanvas(design: design, layout: layout, rows: rows))
        if cache.count > 300 { cache.removeAll() }
        cache[key] = bitmap
        return bitmap
    }

    private static func rows(for design: LabelDesign, layout: LabelCanvas.Layout) -> [LabelCanvas.Row]? {
        if design.textIsEmpty { return [] }
        guard layout.pointSize >= LabelDesign.minimumPointSize, layout.pointSize <= layout.maxPointSize else { return nil }
        let height = design.tape.printableDots
        var availableTop = Int(layout.inset)
        var rows: [LabelCanvas.Row] = []
        for (index, line) in design.lines.enumerated() {
            let text = LabelCanvas.text(for: line, fontSize: layout.fontSize, weight: design.weight)
                .font(.system(size: layout.fontSize, weight: design.weight.weight, design: design.font.design))
                .fontWidth(design.font.width)
                .imageScale(.small)
                .lineLimit(1)
                .fixedSize()
                .alignmentGuide(VerticalAlignment.center) { $0[.firstTextBaseline] }
                .frame(minWidth: 1, minHeight: CGFloat(height * 4), maxHeight: CGFloat(height * 4))
                .foregroundStyle(.black)
                .environment(\.colorScheme, .light)
            let renderer = ImageRenderer(content: text)
            renderer.scale = 1
            guard let image = renderer.cgImage else { return nil }
            let ink = threshold(image, height: image.height)
            let middle = image.height / 2
            let ascent = ink.firstIndex(of: true).map { middle - $0 / image.width } ?? 0
            let descent = ink.lastIndex(of: true).map { $0 / image.width + 1 - middle } ?? 0
            let preferredBaseline = Int(layout.firstBaseline + CGFloat(index) * layout.pitch)
            let baseline = max(preferredBaseline, availableTop + ascent)
            rows.append(LabelCanvas.Row(image: image, ascent: ascent, descent: descent, baseline: baseline))
            availableTop = baseline + descent + 1
        }
        var availableBottom = height - Int(layout.inset)
        for i in rows.indices.reversed() {
            rows[i].baseline = min(rows[i].baseline, availableBottom - rows[i].descent)
            availableBottom = rows[i].baseline - rows[i].ascent - 1
        }
        return availableBottom + 1 >= Int(layout.inset) ? rows : nil
    }

    private static func render(_ canvas: LabelCanvas) -> LabelBitmap {
        let height = canvas.design.tape.printableDots
        let renderer = ImageRenderer(content: canvas)
        renderer.scale = 1
        guard let image = renderer.cgImage, image.width > 0 else {
            return LabelBitmap(width: 1, height: height, ink: Array(repeating: false, count: height))
        }
        return LabelBitmap(width: image.width, height: height, ink: threshold(image, height: height))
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
