import SwiftUI

@MainActor @Observable
final class PrinterSession {
    enum Phase: Equatable {
        case idle
        case connecting
        case ready
        case printing(Double)
        case printed
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    /// True while the Bluetooth link to the printer is open. It drops when the printer turns off or sleeps.
    private(set) var isConnected = false
    private(set) var status: PrinterStatus?
    private(set) var lastError: PrinterError?

    /// Prints labels back to back. The printer leaves each label under the head instead of feeding
    /// it out, which saves the 25 mm between labels. The last one comes out with `feed()`.
    var chainLabels = UserDefaults.standard.bool(forKey: "chainLabels") {
        didSet { UserDefaults.standard.set(chainLabels, forKey: "chainLabels") }
    }

    /// A chained label is still inside the printer, waiting for the next label or a feed.
    private(set) var labelInside = false

    /// Blank tape each label costs on top of its own length.
    var leaderPerLabelMM: Double { chainLabels ? 0 : Self.leaderMM }

    /// The distance from the print head to the cutter. Each label is fed this far after printing,
    /// so it becomes blank tape in front of the next label, unless labels are chained.
    static let leaderMM = 25.0
    /// Print speed from Brother's spec sheet.
    static let speedMMPerSecond = 20.0

    @ObservationIgnored private let link: ByteLink = {
        #if os(macOS)
        RFCOMMLink()
        #else
        AccessoryLink()
        #endif
    }()

    init() {
        link.onClose = { [weak self] in self?.isConnected = false }
        link.onAvailable = { [weak self] in Task { await self?.refresh() } }
    }

    var isBusy: Bool {
        switch phase {
        case .connecting, .printing: true
        default: false
        }
    }

    /// True from the moment Print is pressed until the job ends, including while
    /// it waits for a connection that was already opening.
    var isPrinting: Bool {
        if queued != nil { return true }
        if case .printing = phase { return true }
        return false
    }

    /// A label to print once the connection that's opening finishes.
    private var queued: (bitmap: LabelBitmap, tape: TapeWidth?, chain: Bool)?

    func refresh() async {
        guard !isBusy else { return }
        phase = .connecting
        do {
            status = try await connectAndQuery()
            ConnectionLog.add("Connected to \(status?.modelName ?? "printer")")
            lastError = nil
            phase = .ready
        } catch {
            // A waiting print reports its own error when it retries the connection.
            if queued == nil { fail(error) }
        }
        if let next = queued {
            queued = nil
            await send(next.bitmap, tape: next.tape, chain: next.chain)
        }
    }

    func print(_ design: LabelDesign) async {
        guard !design.isEmpty, let bitmap = LabelRasterizer.bitmap(for: design) else { return }
        await send(bitmap, tape: design.tape, chain: chainLabels)
    }

    /// Feeds the last chained label out to the cutter by printing a blank sliver without chaining.
    func feed() async {
        let blank = LabelBitmap(width: 8, height: 1, ink: Array(repeating: false, count: 8))
        await send(blank, tape: nil, chain: false)
    }

    private func send(_ bitmap: LabelBitmap, tape: TapeWidth?, chain: Bool) async {
        if phase == .connecting {
            queued = (bitmap, tape, chain)
            return
        }
        guard !isBusy else { return }
        phase = .printing(0)
        do {
            let status = try await connectAndQuery()
            self.status = status
            guard status.hasTape else { throw PrinterError.noTape }
            guard status.isReady else { throw PrinterError.notReady(status.problems) }
            if let tape, let loaded = status.tape, loaded != tape {
                throw PrinterError.tapeMismatch(loaded: loaded, label: tape)
            }

            let lines = PTCBP.rasterLines(width: bitmap.width, height: bitmap.height) { bitmap[$0, $1] }
            let job = PTCBP.job(lines: lines, mediaType: status.mediaType,
                                widthMM: status.tapeWidthMM, lengthMM: status.tapeLengthMM, chain: chain)
            var offset = job.startIndex
            while offset < job.endIndex {
                let end = min(offset + 512, job.endIndex)
                try await link.write(job[offset..<end])
                offset = end
                phase = .printing(0.3 * Double(offset) / Double(job.count))
            }

            link.discardReceived()
            try await link.write(PTCBP.printAndFeed)
            try await waitForCompletion(tapeMM: bitmap.lengthMM + (chain ? 0 : Self.leaderMM))
            try? await link.write(PTCBP.reset)
            labelInside = chain
            phase = .printed
            lastError = nil
            Task {
                try? await Task.sleep(for: .seconds(2))
                if phase == .printed { phase = .ready }
            }
        } catch {
            fail(error)
            link.close()
        }
    }

    private func connectAndQuery() async throws -> PrinterStatus {
        let status: PrinterStatus
        do {
            try await link.open()
            status = try await queryStatus()
        } catch PrinterError.noReply, PrinterError.disconnected {
            // A link left over from a printer that slept or switched off. Reconnect once.
            link.close()
            try await link.open()
            status = try await queryStatus()
        }
        isConnected = true
        return status
    }

    private func queryStatus() async throws -> PrinterStatus {
        // The first request after connecting is sometimes lost, so ask a few times.
        for _ in 0..<4 {
            link.discardReceived()
            try await link.write(PTCBP.reset + PTCBP.statusRequest)
            if let status = PrinterStatus(await link.read(32, timeout: .seconds(2))) {
                return status
            }
        }
        throw PrinterError.noReply
    }

    /// Reads status notifications until the printer says it finished.
    /// Closing the link before that leaves the PT-P300BT in an error state.
    private func waitForCompletion(tapeMM: Double) async throws {
        let expected = tapeMM / Self.speedMMPerSecond
        let start = ContinuousClock.now
        let deadline = start + .seconds(expected * 3 + 15)
        while ContinuousClock.now < deadline {
            let reply = await link.read(32, timeout: .milliseconds(250))
            let elapsed = (ContinuousClock.now - start) / .seconds(1)
            phase = .printing(0.3 + 0.69 * min(elapsed / expected, 1))
            guard reply.count == 32, let status = PrinterStatus(reply) else {
                if !link.isOpen { throw PrinterError.disconnected }
                continue
            }
            self.status = status
            switch status.kind {
            case .printingCompleted: return
            case .error: throw PrinterError.notReady(status.problems)
            case .turnedOff: throw PrinterError.disconnected
            default: continue
            }
        }
        throw PrinterError.timedOut
    }

    private func fail(_ error: Error) {
        let printerError = error as? PrinterError
        lastError = printerError
        let message = printerError?.errorDescription ?? error.localizedDescription
        ConnectionLog.add("Failed: \(message)")
        phase = .failed(message)
    }
}
