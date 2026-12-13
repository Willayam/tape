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

    private static func renderLine(_ line: LabelLine, design: LabelDesign, layout: LabelCanvas.Layout) -> LabelBitmap? {
        let rowHeight = max(CGFloat(design.tape.printableDots), layout.fontSize.rounded(.up)) * 4
        let text = LabelCanvas.text(for: line, fontSize: layout.fontSize, weight: design.weight)
            .font(.system(size: layout.fontSize, weight: design.weight.weight, design: design.font.design))
            .fontWidth(design.font.width)
            .imageScale(.small)
            .lineLimit(1)
            .fixedSize()
            .alignmentGuide(VerticalAlignment.center) { $0[.firstTextBaseline] }
            .frame(minWidth: 1, minHeight: rowHeight, maxHeight: rowHeight)
            .foregroundStyle(.black)
            .environment(\.colorScheme, .light)
        let renderer = ImageRenderer(content: text)
        renderer.scale = 1
        guard let image = renderer.cgImage else { return nil }
        return LabelBitmap(width: image.width, height: image.height, ink: threshold(image, height: image.height))
    }

    private static func textBitmap(for design: LabelDesign, layout: LabelCanvas.Layout) -> LabelBitmap? {
        guard LabelDesign.pointSizeRange.contains(layout.pointSize) else { return nil }
        var rows: [LabelBitmap] = []
        for line in design.lines {
            guard let row = renderLine(line, design: design, layout: layout) else { return nil }
            rows.append(row)
        }
        let height = design.tape.printableDots
        let width = rows.map(\.width).max() ?? 0
        let columns = rows.map { row in
            let space = width - row.width
            let x = switch design.alignment {
            case .leading: 0
            case .center: (space + 1) / 2
            case .trailing: space
            }
            return inkColumns(row, x: x)
        }

        let inset = Int(layout.inset)
        var bottom = Array(repeating: height - inset, count: width)
        var lowestBaseline = Array(repeating: Int.max, count: rows.count)
        for i in rows.indices.reversed() {
            for column in columns[i] {
                lowestBaseline[i] = min(lowestBaseline[i], bottom[column.x] - column.bottom)
            }
            for column in columns[i] {
                bottom[column.x] = lowestBaseline[i] + column.top
            }
        }

        var ink = [Bool](repeating: false, count: width * height)
        var top = Array(repeating: inset, count: width)
        var preferredTop = inset
        for i in rows.indices {
            var preferred = Int(layout.firstBaseline + CGFloat(i) * layout.pitch)
            for column in columns[i] {
                guard top[column.x] - column.top <= lowestBaseline[i] else { return nil }
                preferred = max(preferred, preferredTop - column.top)
            }
            let baseline = min(lowestBaseline[i], preferred)
            for column in columns[i] {
                top[column.x] = baseline + column.bottom
                preferredTop = max(preferredTop, top[column.x] + 1)
                for y in column.dots {
                    ink[(baseline + y) * width + column.x] = true
                }
            }
        }
        return LabelBitmap(width: width, height: height, ink: ink)
    }

    private struct InkColumn {
        let x: Int
        let dots: [Int]
        var top: Int { dots[0] }
        var bottom: Int { dots[dots.count - 1] + 1 }
    }

    private static func inkColumns(_ row: LabelBitmap, x offset: Int) -> [InkColumn] {
        var dots = [[Int]](repeating: [], count: row.width)
        for i in row.ink.indices where row.ink[i] {
            dots[i % row.width].append(i / row.width - row.height / 2)
        }
        return dots.indices.compactMap { x in
            dots[x].isEmpty ? nil : InkColumn(x: offset + x, dots: dots[x])
        }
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
