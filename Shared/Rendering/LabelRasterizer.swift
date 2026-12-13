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
        let textImage: CGImage?
        if design.textIsEmpty {
            textImage = nil
        } else {
            guard let image = textBitmap(for: design, layout: layout)?.image(ink: (0, 0, 0)) else { return nil }
            textImage = image
        }
        let bitmap = render(LabelCanvas(design: design, layout: layout, textImage: textImage))
        if cache.count > 300 { cache.removeAll() }
        cache[key] = bitmap
        return bitmap
    }

    // The widest tape has 64 printable dots, so a column of ink fits in one word.
    private struct Row {
        let columns: [UInt64]
        let height: Int
        let ascent: Int
    }

    private static func renderLine(_ line: LabelLine, design: LabelDesign, layout: LabelCanvas.Layout) -> Row? {
        let rowHeight = max(CGFloat(design.tape.printableDots), layout.fontSize.rounded(.up)) * 4
        let padding = Int(layout.fontSize.rounded(.up))
        let text = LabelCanvas.text(for: line, fontSize: layout.fontSize, weight: design.weight)
            .font(.system(size: layout.fontSize, weight: design.weight.weight, design: design.font.design))
            .fontWidth(design.font.width)
            .imageScale(.small)
            .lineLimit(1)
            .fixedSize()
            .alignmentGuide(VerticalAlignment.center) { $0[.firstTextBaseline] }
            .frame(minWidth: 1, minHeight: rowHeight, maxHeight: rowHeight)
            .padding(.horizontal, CGFloat(padding))
            .foregroundStyle(.black)
            .environment(\.colorScheme, .light)
        let renderer = ImageRenderer(content: text)
        renderer.scale = 1
        guard let image = renderer.cgImage else { return nil }
        let ink = threshold(image, height: image.height)
        let width = image.width
        guard let first = ink.firstIndex(of: true), let last = ink.lastIndex(of: true) else {
            return Row(columns: Array(repeating: 0, count: width - 2 * padding), height: 0, ascent: 0)
        }
        let top = first / width
        let height = last / width - top + 1
        guard height <= design.tape.printableDots - 2 * Int(layout.inset) else { return nil }

        // Keep the text's normal width and any ink beyond it, such as the tip of a serif f.
        var columns = [UInt64](repeating: 0, count: width)
        var left = padding, right = width - padding
        for i in first...last where ink[i] {
            let x = i % width
            columns[x] |= 1 << (i / width - top)
            left = min(left, x)
            right = max(right, x + 1)
        }
        return Row(columns: Array(columns[left..<right]), height: height, ascent: image.height / 2 - top)
    }

    private static func textBitmap(for design: LabelDesign, layout: LabelCanvas.Layout) -> LabelBitmap? {
        guard LabelDesign.pointSizeRange.contains(layout.pointSize) else { return nil }
        var rows: [Row] = []
        for line in design.lines {
            guard let row = renderLine(line, design: design, layout: layout) else { return nil }
            rows.append(row)
        }
        let height = design.tape.printableDots
        let width = rows.map { $0.columns.count }.max() ?? 0
        let inset = Int(layout.inset)
        var columns = [UInt64](repeating: 0, count: width)

        // Try the usual baselines first. For up to three lines, move a row only when
        // its dots would hit the edge or another row. An accent can sit beside a tail.
        func place(_ i: Int, after baseline: Int, preferredTop: Int) -> Bool {
            guard i < rows.count else { return true }
            let row = rows[i]
            if row.height == 0 { return place(i + 1, after: baseline, preferredTop: preferredTop) }
            let space = width - row.columns.count
            let x = switch design.alignment {
            case .leading: 0
            case .center: (space + 1) / 2
            case .trailing: space
            }
            let first = max(inset, baseline + 1 - row.ascent)
            let last = height - inset - row.height
            guard first <= last else { return false }
            let preferred = max(preferredTop, Int(layout.firstBaseline + CGFloat(i) * layout.pitch) - row.ascent)
            for y in (first...last).sorted(by: { abs($0 - preferred) < abs($1 - preferred) }) {
                if row.columns.indices.contains(where: { columns[x + $0] & (row.columns[$0] << y) != 0 }) { continue }
                for j in row.columns.indices { columns[x + j] |= row.columns[j] << y }
                if place(i + 1, after: y + row.ascent, preferredTop: max(preferredTop, y + row.height + 1)) {
                    return true
                }
                for j in row.columns.indices { columns[x + j] ^= row.columns[j] << y }
            }
            return false
        }
        guard place(0, after: -height, preferredTop: inset) else { return nil }
        let ink = (0..<(width * height)).map { columns[$0 % width] & (1 << ($0 / width)) != 0 }
        return LabelBitmap(width: width, height: height, ink: ink)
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
