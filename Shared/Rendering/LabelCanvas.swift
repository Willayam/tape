import SwiftUI

/// The label drawn at print resolution, one point per printer dot.
/// The preview and the printer both rasterize this view, so they cannot disagree.
struct LabelCanvas: View {
    let design: LabelDesign
    let layout: Layout
    let rows: [Row]

    struct Layout {
        let inset: CGFloat
        let lineHeight: CGFloat
        let maxPointSize: Double
        let pointSize: Double
        let firstBaseline: CGFloat
        let pitch: CGFloat

        var fontSize: CGFloat { pointSize * LabelDesign.dotsPerPoint }

        init(_ design: LabelDesign) {
            let height = CGFloat(design.tape.printableDots)
            inset = design.style == .plain ? 0 : max(3, (height * 0.1).rounded())
            let count = CGFloat(max(design.lines.count, 1))
            let available = height - inset * 2
            lineHeight = available / count

            let font = LabelText.font(design.font, weight: design.weight, size: LabelDesign.dotsPerPoint)
            let gap = max(1, (height * 0.03).rounded())
            let capitalRows = font.capHeight * count
            let heightPerPoint = max(font.ascender, capitalRows) - font.descender
            let maximum = (available - gap * (count - 1)) / heightPerPoint
            maxPointSize = (maximum * 10).rounded(.down) / 10
            pointSize = design.pointSize ?? maxPointSize

            let capHeight = font.capHeight * pointSize
            pitch = capHeight.rounded(.up) + gap
            let blockHeight = capHeight + pitch * (count - 1) - font.descender * pointSize
            firstBaseline = ((height - blockHeight) / 2 + capHeight).rounded()
        }
    }

    struct Row {
        let image: CGImage
        let ascent: Int
        let descent: Int
        var baseline: Int
    }

    var body: some View {
        let height = CGFloat(design.tape.printableDots)
        let framed = design.style != .plain
        let endPadding = (design.endPaddingMM * LabelDesign.dotsPerMM).rounded()
        let padding = endPadding + (framed ? layout.inset + layout.lineHeight * 0.3 : 0)
        let qr = design.qrCode.flatMap(QRCode.make)
        let hasText = !design.textIsEmpty
        let side = Int(height)
        // Four squares of white between the code and the text, the quiet zone QR readers expect.
        let quietZone = qr.map { (CGFloat(side) * 4 / CGFloat($0.modules)).rounded(.up) } ?? 0
        // Plain text needs no padding of its own after the code. A frame keeps its padding inside.
        let qrTrailing = hasText ? (framed ? quietZone : 0) : endPadding
        let qrWidth = qr == nil ? 0 : endPadding + CGFloat(side) + qrTrailing
        let fixedWidth = design.fixedLengthMM.map { CGFloat(($0 * LabelDesign.dotsPerMM).rounded()) }

        HStack(spacing: 0) {
            if let qr, let image = qr.image(side: side) {
                Image(decorative: image, scale: 1)
                    .interpolation(.none)
                    .frame(width: CGFloat(side), height: CGFloat(side))
                    .padding(.leading, endPadding)
                    .padding(.trailing, qrTrailing)
            }
            if hasText || qr == nil {
                ZStack(alignment: Alignment(horizontal: design.alignment.horizontal, vertical: .center)) {
                    ForEach(rows.indices, id: \.self) { index in
                        let row = rows[index]
                        Image(decorative: row.image, scale: 1)
                            .renderingMode(.template)
                            .interpolation(.none)
                            .offset(y: CGFloat(row.baseline) - height / 2)
                    }
                }
                .padding(.leading, qr != nil && !framed ? quietZone : padding)
                .padding(.trailing, padding)
                .frame(
                    minWidth: fixedWidth.map { max(0, $0 - qrWidth) },
                    alignment: Alignment(horizontal: design.alignment.horizontal, vertical: .center)
                )
                .frame(height: height)
                .foregroundStyle(design.style == .inverted ? Color.white : Color.black)
                .background { background(height: height) }
            }
        }
        .frame(minWidth: fixedWidth, alignment: .leading)
        .frame(height: height)
        .background(Color.white)
        .fixedSize(horizontal: true, vertical: false)
        .environment(\.colorScheme, .light)
    }

    @ViewBuilder
    private func background(height: CGFloat) -> some View {
        let radius = (height * 0.2).rounded()
        ZStack {
            Color.white
            switch design.style {
            case .plain:
                EmptyView()
            case .outlined:
                RoundedRectangle(cornerRadius: radius)
                    .inset(by: 1.5)
                    .stroke(Color.black, lineWidth: 3)
            case .inverted:
                RoundedRectangle(cornerRadius: radius).fill(Color.black)
            }
        }
    }

    static func text(for line: LabelLine, fontSize: CGFloat, weight: LabelWeight) -> Text {
        line.reduce(Text(verbatim: "")) { result, segment in
            switch segment {
            case .text(let string):
                return Text("\(result)\(Text(verbatim: string))")
            case .symbol(let name):
                guard let glyph = FontIcons.glyph(name, weight: weight) else {
                    return Text("\(result)\(Image(systemName: name))")
                }
                let icon = Text(verbatim: glyph.character)
                    .font(.custom(glyph.fontName, fixedSize: fontSize * FontIcons.scale))
                    .baselineOffset(FontIcons.baselineOffset(fontSize: fontSize))
                return Text("\(result)\(icon)")
            }
        }
    }
}
