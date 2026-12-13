import SwiftUI

/// The printer button in the toolbar. Its label says whether the printer is connected,
/// and its menu explains why not and holds the few printer settings.
struct PrinterStatusMenu: View {
    @Environment(PrinterSession.self) private var printer
    @State private var showingProblem = false

    var body: some View {
        @Bindable var printer = printer
        Menu {
            if printer.isConnected, let status = printer.status {
                Text("Connected to \(status.modelName)")
                Text(status.tapeDescription ?? "No tape loaded")
                if let power = status.powerDescription { Text(power) }
                ForEach(status.problems, id: \.self) { Text($0) }
            } else {
                Button("Connect", systemImage: "arrow.clockwise") {
                    Task {
                        await printer.refresh()
                        showingProblem = !printer.isConnected
                    }
                }
                .disabled(printer.isBusy)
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
            #if os(macOS)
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
            .labelStyle(.titleAndIcon)
            #else
            // An iPhone toolbar drops the text of a Label and keeps only its icon.
            HStack(spacing: 6) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 9, height: 9)
                Text(summary)
            }
            .padding(.horizontal, 6)
            #endif
        }
        .fixedSize()
        .help("Printer status")
        .alert("Not connected", isPresented: $showingProblem) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(notConnectedReason)
        }
    }

    private var notConnectedReason: String {
        if case .failed(let message) = printer.phase { return message }
        return "Turn the printer on, then choose Connect."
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
