import SwiftUI

struct LabelEditorView: View {
    @Binding var design: LabelDesign

    @Environment(PrinterSession.self) private var printer
    @State private var controller = EditorController()
    @State private var showingSymbols = false
    @State private var printRequested = false
    @State private var printError: String?
    @State private var editing = false
    @State private var showingQRCode = false

    private var maxLines: Int {
        switch design.tape {
        case .mm12: 3
        case .mm9: 2
        case .mm6, .mm3_5: 1
        }
    }

    private var usedLines: Int {
        design.lines.filter { !LabelCanvas.isBlank($0) }.count
    }

    var body: some View {
        let bitmap = LabelRasterizer.bitmap(for: design)
        let canPrint = !design.isEmpty && bitmap != nil
        Form {
            #if os(macOS)
            Section {
                preview(bitmap: bitmap)
                    .padding(.vertical, 16)
            }
            #endif

            Section {
                ZStack(alignment: .topLeading) {
                    LabelTextView(lines: $design.lines, font: design.font, weight: design.weight,
                                  maxLines: maxLines, controller: controller)
                        .frame(height: CGFloat(min(maxLines, max(1, design.lines.count))) * LabelTextView.fontSize * 1.3 + 22)
                    if design.textIsEmpty {
                        Text("Type your label")
                            .font(.system(size: LabelTextView.fontSize, design: design.font.design))
                            .foregroundStyle(.tertiary)
                            .padding(.top, 10)
                            .padding(.leading, 7)
                            .allowsHitTesting(false)
                    }
                }
                HStack(spacing: 8) {
                    symbolButton
                    #if os(iOS)
                    Spacer()
                    #endif
                    qrButton
                }
                #if os(iOS)
                .buttonStyle(.borderless)
                #endif
            } header: {
                Text("Text")
            } footer: {
                if let code = design.qrCode.flatMap(QRCode.make), !code.fits(design.tape) {
                    Text("The QR code's squares come out too small to scan on \(design.tape.title) tape. Use 12 mm tape.")
                        .foregroundStyle(.red)
                } else {
                    Text(maxLines == 1 ? "This tape fits one line." : "Press Return for a new line. This tape fits \(maxLines).")
                }
            }

            Section {
                LabeledContent("Font") {
                    HStack(spacing: 4) {
                        Picker("Font", selection: $design.font) {
                            ForEach(LabelFont.allCases) { Text($0.title).tag($0) }
                        }
                        Picker("Weight", selection: $design.weight) {
                            ForEach(LabelWeight.allCases) { Text($0.title).tag($0) }
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()
                }
                HStack {
                    Picker("Look", selection: $design.style) {
                        ForEach(LabelStyle.allCases) { Text($0.title).tag($0) }
                    }
                    if usedLines > 1 || design.fixedLengthMM != nil {
                        Picker("Alignment", selection: $design.alignment) {
                            ForEach(LabelAlignment.allCases) {
                                Label($0.rawValue.capitalized, systemImage: $0.symbol).labelStyle(.iconOnly).tag($0)
                            }
                        }
                        .fixedSize()
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                sizeRow
            } header: {
                Text("Style")
            } footer: {
                sizeNote
            }

            Section("Tape") {
                Picker("Width", selection: $design.tape) {
                    ForEach(TapeWidth.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                Stepper(value: $design.endPaddingMM, in: 0...20, step: 1) {
                    LabeledContent("Space at each end", value: "\(Int(design.endPaddingMM)) mm")
                }
                Toggle("Fixed length", isOn: fixedLengthEnabled)
                if let length = design.fixedLengthMM {
                    Stepper(value: fixedLength, in: 10...400, step: 5) {
                        LabeledContent("Length", value: "\(Int(length)) mm")
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(design.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .top, spacing: 0) {
            preview(bitmap: bitmap)
                .padding(.horizontal)
                .padding(.vertical, 10)
                .background(Color(.systemGroupedBackground))
        }
        .safeAreaInset(edge: .bottom) {
            if !editing {
                HStack {
                    if printer.labelInside { feedButton }
                    printButton(enabled: canPrint)
                }
                .controlSize(.large)
                .padding(.horizontal)
                .padding(.bottom, 8)
            }
        }
        #endif
        .toolbar {
            ToolbarItem(placement: .automatic) {
                PrinterStatusMenu()
            }
            #if os(macOS)
            if printer.labelInside {
                ToolbarItem(placement: .primaryAction) {
                    feedButton
                }
            }
            ToolbarItem(placement: .primaryAction) {
                printButton(enabled: canPrint)
                    .labelStyle(.titleOnly)
            }
            #endif
        }
        .onChange(of: printer.phase) { _, phase in
            guard printRequested else { return }
            switch phase {
            case .failed(let message):
                printRequested = false
                printError = message
            case .printed, .ready, .idle:
                printRequested = false
            default:
                break
            }
        }
        .alert("Couldn't print", isPresented: Binding(get: { printError != nil }, set: { if !$0 { printError = nil } })) {
            if case .tapeMismatch(let loaded, _)? = printer.lastError {
                tapeMismatchAction(for: loaded)
                Button("Cancel", role: .cancel) {}
            } else {
                Button("OK", role: .cancel) {}
            }
        } message: {
            Text(printError ?? "")
        }
        .task {
            controller.showSymbolPicker = { showingSymbols = true }
            controller.editingChanged = { editing = $0 }
            if design.isEmpty {
                try? await Task.sleep(for: .milliseconds(150))
                controller.focus()
            }
        }
    }

    private func preview(bitmap: LabelBitmap?) -> some View {
        #if os(iOS)
        let maxScale: CGFloat = 1.2
        #else
        let maxScale: CGFloat = 3
        #endif
        return Group {
            if let bitmap {
                TapePreview(design: design, bitmap: bitmap, status: printer.status, maxScale: maxScale,
                            leaderMM: printer.leaderPerLabelMM)
            } else if let size = design.pointSize {
                VStack(spacing: 8) {
                    if LabelDesign.pointSizeRange.contains(size) {
                        Label("\(size.formatted()) pt doesn't fit on \(design.tape.title) tape.",
                              systemImage: "exclamationmark.triangle")
                    } else {
                        Label("Enter a size between 4 and 72 pt.", systemImage: "exclamationmark.triangle")
                    }
                    if let largest = LabelRasterizer.layout(for: design).largestFixedSize {
                        Button("Use \(largest.formatted()) pt") {
                            design.pointSize = largest
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .font(.subheadline)
            }
        }
        .frame(maxWidth: .infinity)
        .animation(.snappy(duration: 0.2), value: design.renderKey)
    }

    private var sizeRow: some View {
        let shown = design.pointSize ?? LabelRasterizer.layout(for: design).maxPointSize
        let range = LabelDesign.pointSizeRange
        return HStack {
            Text("Size")
            Spacer()
            fitButton
            TextField("Size", value: Binding(
                get: { design.pointSize },
                set: { if let value = $0, value.isFinite { design.pointSize = value } }
            ), format: .number.grouping(.never), prompt: Text(shown.formatted()))
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.trailing)
            .frame(width: 52)
            #if os(iOS)
            .keyboardType(.decimalPad)
            #endif
            Text("pt")
                .foregroundStyle(.secondary)
            Stepper(
                "Size",
                onIncrement: shown < range.upperBound ? { design.pointSize = shown.rounded(.down) + 1 } : nil,
                onDecrement: shown > range.lowerBound ? { design.pointSize = shown.rounded(.up) - 1 } : nil
            )
            .labelsHidden()
        }
        .monospacedDigit()
    }

    @ViewBuilder
    private var fitButton: some View {
        let button = Button("Fit") { design.pointSize = nil }
            .controlSize(.small)
            .help("Make this label as big as the tape allows")
        if design.pointSize == nil {
            button.buttonStyle(.borderedProminent)
        } else {
            button.buttonStyle(.bordered)
        }
    }

    @ViewBuilder
    private var sizeNote: some View {
        let layout = LabelRasterizer.layout(for: design)
        if design.textIsEmpty {
            Text("A fixed size stays the same when you change the text.")
        } else if let size = design.pointSize, let largest = layout.largestFixedSize {
            if layout.fits {
                Text("Prints at exactly \(size.formatted()) pt. This label fits up to \(largest.formatted()) pt.")
            } else {
                Text("Choose 4 to \(largest.formatted()) pt, or use Fit.")
                    .foregroundStyle(.red)
            }
        } else if !layout.fits {
            Text("Use Fit or remove a line.")
                .foregroundStyle(.red)
        } else {
            Text("Fit adjusts the size for each label. Enter a size to keep it the same.")
        }
    }

    @ViewBuilder
    private var symbolButton: some View {
        let button = Button {
            showingSymbols = true
        } label: {
            Label("Insert symbol", systemImage: "star.square.on.square")
        }
        .keyboardShortcut("k")
        #if os(macOS)
        button.popover(isPresented: $showingSymbols, arrowEdge: .bottom) {
            SymbolPicker { name in
                DispatchQueue.main.async { controller.insertSymbol(name) }
            }
            .frame(width: 460, height: 500)
        }
        #else
        button.sheet(isPresented: $showingSymbols) {
            SymbolPicker { name in
                DispatchQueue.main.async { controller.insertSymbol(name) }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        #endif
    }

    @ViewBuilder
    private var qrButton: some View {
        let button = Button {
            showingQRCode = true
        } label: {
            Label(design.qrCode == nil ? "Add QR code" : "Edit QR code", systemImage: "qrcode")
        }
        let editor = QRCodeEditor(qrCode: $design.qrCode, tape: design.tape) { showingQRCode = false }
        #if os(macOS)
        button.popover(isPresented: $showingQRCode, arrowEdge: .bottom) {
            editor.frame(width: 400)
        }
        #else
        button.sheet(isPresented: $showingQRCode) {
            editor
                .presentationDetents([.height(320)])
                .presentationDragIndicator(.visible)
        }
        #endif
    }

    @ViewBuilder
    private func printButton(enabled: Bool) -> some View {
        let button = Button(action: startPrint) {
            Group {
                if printer.isPrinting {
                    HStack(spacing: 8) {
                        ProgressView(value: printProgress)
                            .progressViewStyle(.circular)
                            .controlSize(.small)
                        Text("Printing")
                    }
                } else if printer.phase == .printed {
                    Label("Printed", systemImage: "checkmark")
                } else {
                    Label("Print", systemImage: "printer")
                }
            }
            .frame(maxWidth: maxButtonWidth)
            #if os(macOS)
            .padding(.horizontal, 6)
            #endif
        }
        .keyboardShortcut("p")
        .disabled(!enabled)
        if enabled {
            button.buttonStyle(.borderedProminent)
        } else {
            button.buttonStyle(.bordered)
        }
    }

    /// Shown while a chained label waits inside the printer, so it can come out without printing another.
    private var feedButton: some View {
        Button {
            Task { await printer.feed() }
        } label: {
            Label("Feed Out", systemImage: "scissors")
        }
        .buttonStyle(.bordered)
        .disabled(printer.isBusy)
        .help("Feed the last label out to the cutter")
    }

    private var printProgress: Double {
        if case .printing(let progress) = printer.phase { progress } else { 0 }
    }

    private var maxButtonWidth: CGFloat? {
        #if os(iOS)
        .infinity
        #else
        nil
        #endif
    }

    private func startPrint() {
        let label = design
        printRequested = true
        Task { await printer.print(label) }
    }

    private func tapeMismatchAction(for loaded: TapeWidth) -> some View {
        var retry = design
        retry.tape = loaded
        let canRetry = !retry.isEmpty && LabelRasterizer.layout(for: retry).fits
        return Button(canRetry ? "Print on \(loaded.title)" : "Switch to \(loaded.title)") {
            design.tape = loaded
            if canRetry { startPrint() }
        }
    }

    private var fixedLengthEnabled: Binding<Bool> {
        Binding(
            get: { design.fixedLengthMM != nil },
            set: { on in
                let current = LabelRasterizer.bitmap(for: design)?.lengthMM ?? 40
                design.fixedLengthMM = on ? max(10, (current / 5).rounded(.up) * 5) : nil
            }
        )
    }

    private var fixedLength: Binding<Double> {
        Binding(get: { design.fixedLengthMM ?? 40 }, set: { design.fixedLengthMM = $0 })
    }
}
