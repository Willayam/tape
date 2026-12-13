#if os(iOS)
import ExternalAccessory

/// Talks to the printer through iOS's accessory framework. The PT-P300BT is an MFi Bluetooth accessory,
/// so iOS only hands out a session for the protocol string listed in Info.plist.
final class AccessoryLink: ByteLink, StreamDelegate {
    static let protocolString = "com.brother.ptcbp"

    private var session: EASession?
    private var pendingOut = Data()
    private var writeContinuation: CheckedContinuation<Void, Error>?

    override var isOpen: Bool { session != nil }

    /// iOS owns the Bluetooth connection. These notifications let the app open its session as soon as
    /// iOS has the printer, and notice when the printer turns off or sleeps.
    override init() {
        super.init()
        EAAccessoryManager.shared().registerForLocalNotifications()
        let center = NotificationCenter.default
        center.addObserver(forName: .EAAccessoryDidConnect, object: nil, queue: .main) { [weak self] note in
            let accessory = note.userInfo?[EAAccessoryKey] as? EAAccessory
            ConnectionLog.add("iOS connected \(accessory?.name ?? "an accessory") \(accessory?.protocolStrings ?? [])")
            guard accessory?.protocolStrings.contains(Self.protocolString) == true else { return }
            MainActor.assumeIsolated { self?.onAvailable?() }
        }
        center.addObserver(forName: .EAAccessoryDidDisconnect, object: nil, queue: .main) { [weak self] note in
            let accessory = note.userInfo?[EAAccessoryKey] as? EAAccessory
            ConnectionLog.add("iOS disconnected \(accessory?.name ?? "an accessory")")
            MainActor.assumeIsolated {
                guard let self, let accessory, self.session?.accessory?.connectionID == accessory.connectionID else { return }
                self.close()
            }
        }
    }

    override func open() async throws {
        if session != nil { return }
        let accessories = EAAccessoryManager.shared().connectedAccessories
        ConnectionLog.add("iOS lists \(accessories.count) accessories: \(accessories.map { "\($0.name) \($0.protocolStrings)" })")
        guard let accessory = accessories.first(where: { $0.protocolStrings.contains(Self.protocolString) }) else {
            if let other = accessories.first(where: { $0.name.hasPrefix("PT-") || $0.manufacturer.contains("Brother") }) {
                throw PrinterError.connectFailed(
                    "\(other.name) is connected but offers \(other.protocolStrings.joined(separator: ", ")) instead of \(Self.protocolString)."
                )
            }
            throw PrinterError.notPaired("Turn the printer on, then open Settings › Bluetooth on this phone and tap PT-P300BT. If it asks for a PIN, enter 0000. Tape connects when you come back.")
        }
        guard let session = EASession(accessory: accessory, forProtocol: Self.protocolString) else {
            throw PrinterError.connectFailed("iOS wouldn't open a session with \(accessory.name). Turn the printer off and on.")
        }
        for stream in [session.inputStream as Stream?, session.outputStream] {
            stream?.delegate = self
            stream?.schedule(in: .main, forMode: .default)
            stream?.open()
        }
        self.session = session
    }

    override func write(_ data: Data) async throws {
        guard session != nil else { throw PrinterError.disconnected }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            pendingOut += data
            writeContinuation = continuation
            pump()
        }
    }

    override func close() {
        for stream in [session?.inputStream as Stream?, session?.outputStream] {
            stream?.delegate = nil
            stream?.close()
            stream?.remove(from: .main, forMode: .default)
        }
        session = nil
        pendingOut.removeAll()
        writeContinuation?.resume(throwing: PrinterError.disconnected)
        writeContinuation = nil
        didDisconnect()
    }

    private func pump() {
        guard let output = session?.outputStream else { return }
        while !pendingOut.isEmpty && output.hasSpaceAvailable {
            let written = pendingOut.withUnsafeBytes { buffer in
                output.write(buffer.bindMemory(to: UInt8.self).baseAddress!, maxLength: buffer.count)
            }
            if written < 0 {
                close()
                return
            }
            if written == 0 { break }
            pendingOut.removeFirst(written)
        }
        if pendingOut.isEmpty, let pending = writeContinuation {
            writeContinuation = nil
            pending.resume()
        }
    }

    private func drainInput() {
        guard let input = session?.inputStream else { return }
        var buffer = [UInt8](repeating: 0, count: 256)
        while input.hasBytesAvailable {
            let count = input.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            receive(Data(buffer[0..<count]))
        }
    }

    // The streams run on the main run loop, so these arrive on the main thread.
    nonisolated func stream(_ stream: Stream, handle event: Stream.Event) {
        MainActor.assumeIsolated {
            switch event {
            case .hasBytesAvailable: drainInput()
            case .hasSpaceAvailable: pump()
            case .errorOccurred, .endEncountered: close()
            default: break
            }
        }
    }
}
#endif
