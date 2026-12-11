import SwiftUI

/// The printer button in the toolbar. Its label says whether the printer is connected,
/// and its menu explains why not and holds the few printer settings.
struct PrinterStatusMenu: View {
    @Environment(PrinterSession.self) private var printer

    var body: some View {
        @Bindable var printer = printer
        Menu {
            if printer.isConnected, let status = printer.status {
                Text("Connected to \(status.modelName)")
                Text(status.tapeDescription ?? "No tape loaded")
                if let power = status.powerDescription { Text(power) }
                ForEach(status.problems, id: \.self) { Text($0) }
            } else {
                Text(notConnectedReason)
                Button("Connect", systemImage: "arrow.clockwise") {
                    Task { await printer.refresh() }
                }
                .disabled(printer.isBusy)
                #if os(iOS)
                Button("Pair Printer…", systemImage: "link") {
                    Task {
                        await AccessoryLink.pair()
                        await printer.refresh()
                    }
                }
                #endif
            }
            Divider()
            Toggle("Save Tape Between Labels", systemImage: "rectangle.split.3x1", isOn: $printer.chainLabels)
            if printer.chainLabels {
                Button("Feed Out Last Label", systemImage: "scissors") {
                    Task { await printer.feed() }
                }
                .disabled(printer.isBusy)
            }
        } label: {
            Label {
                Text(summary)
            } icon: {
                Image(systemName: "printer")
                    .overlay(alignment: .bottomTrailing) {
                        Circle()
                            .fill(dotColor)
                            .frame(width: 7, height: 7)
                            .offset(x: 3, y: 2)
                    }
            }
            #if os(macOS)
            .labelStyle(.titleAndIcon)
            #endif
        }
        .fixedSize()
        .help("Printer status")
    }

    private var notConnectedReason: String {
        if case .failed(let message) = printer.phase { return message }
        #if os(iOS)
        return "Turn the printer on. Tape connects by itself."
        #else
        return "Turn the printer on, then choose Connect."
        #endif
    }

    private var summary: String {
        if printer.isPrinting { return "Printing…" }
        if printer.phase == .connecting { return "Connecting…" }
        guard printer.isConnected, let status = printer.status else { return "Not connected" }
        if !status.hasTape { return "No tape" }
        return status.problems.first ?? "Connected"
    }

    private var dotColor: Color {
        if printer.isBusy { return .blue }
        guard printer.isConnected, let status = printer.status else { return .gray }
        return status.isReady && status.hasTape ? .green : .orange
    }
}
