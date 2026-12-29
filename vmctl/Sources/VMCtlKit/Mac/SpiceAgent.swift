import Foundation

/// Talks to SPICE's agent in a guest about the clipboard, with its text only.
///
/// Whoever copies something "grabs" the clipboard, which tells the other side
/// that there is text. The text itself follows when the other side requests it.
/// See https://www.spice-space.org/agent-protocol.html
final class SpiceAgent {
    /// What came from the guest
    enum Event: Equatable {
        /// It wants the text that was offered: answer with send(text:)
        case wantsText
        case copied(String)
    }

    private enum Kind: UInt32 {
        case clipboard = 4, capabilities = 6, grab, request, release
    }

    private enum Capability: UInt32 {
        case clipboardByDemand = 5, clipboardSelection = 6
        var bit: UInt32 { 1 << rawValue }
    }

    private static let clientPort: UInt32 = 1, protocolVersion: UInt32 = 1
    private static let utf8Text: UInt32 = 1
    private static let largestChunk = 1024
    /// More than this is nothing we asked for
    private static let largestMessage = 16 << 20

    /// Gets what is for the guest
    private let output: (Data) -> Void
    private var received = Data()
    private var message = Data()

    private var guestCapabilities: UInt32 = 0
    private var isShared = false
    /// Whether the guest can have the Mac's text, or could if it had an agent
    private var isOffering = false
    private var isWaitingForText = false

    init(output: @escaping (Data) -> Void) { self.output = output }

    // MARK: To the guest

    /// An agent has started in the guest, or left.
    func connectionChanged(isOpen: Bool) {
        received = Data()
        message = Data()
        guestCapabilities = 0
        isWaitingForText = false
        if isOpen { sendCapabilities(askingForTheirs: true) }
    }

    /// - hasText: whether the Mac has text to offer
    func share(_ shared: Bool, hasText: Bool) {
        isShared = shared
        if !shared { isWaitingForText = false }
        let offers = shared && hasText
        if offers { sendClipboard(.grab, [Self.utf8Text]) } else if isOffering { sendClipboard(.release, []) }
        isOffering = offers
    }

    func send(text: String) {
        if isOffering { sendClipboard(.clipboard, [Self.utf8Text], Data(text.utf8)) }
    }

    private func sendCapabilities(askingForTheirs: Bool) {
        let ours = Capability.clipboardByDemand.bit | Capability.clipboardSelection.bit
        send(.capabilities, Self.data([askingForTheirs ? 1 : 0, ours]))
    }

    private func sendClipboard(_ kind: Kind, _ numbers: [UInt32], _ extra: Data = Data()) {
        guard guestCapabilities & Capability.clipboardByDemand.bit != 0 else { return }
        // Which clipboard it is, as X has several: 0 is the usual one
        let selection: [UInt32] = hasSelections ? [0] : []
        send(kind, Self.data(selection + numbers) + extra)
    }

    private var hasSelections: Bool { guestCapabilities & Capability.clipboardSelection.bit != 0 }

    private func send(_ kind: Kind, _ body: Data) {
        // protocol, type, 8 bytes for the sender's own use, size
        let whole = Self.data([Self.protocolVersion, kind.rawValue, 0, 0, UInt32(body.count)]) + body
        var chunks = Data()
        for start in stride(from: 0, to: whole.count, by: Self.largestChunk) {
            let chunk = whole.dropFirst(start).prefix(Self.largestChunk)
            chunks += Self.data([Self.clientPort, UInt32(chunk.count)]) + chunk
        }
        output(chunks)
    }

    // MARK: From the guest

    func receive(_ data: Data) -> [Event] {
        received += data
        var events: [Event] = []
        while received.count >= 8 {
            let size = Int(Self.number(in: received, at: 4))
            guard size <= Self.largestMessage else {
                received = Data()
                message = Data()
                break
            }
            guard received.count >= 8 + size else { break }
            message += received.dropFirst(8).prefix(size)
            received = Data(received.dropFirst(8 + size))
            if let event = nextMessage() { events.append(event) }
        }
        return events
    }

    /// Handles the message if all of it is here. No chunk has parts of two.
    private func nextMessage() -> Event? {
        guard message.count >= 20 else { return nil }
        let size = Int(Self.number(in: message, at: 16))
        guard size <= Self.largestMessage, message.count <= 20 + size else {
            message = Data()
            return nil
        }
        guard message.count == 20 + size else { return nil }
        let kind = Kind(rawValue: Self.number(in: message, at: 4))
        let body = Data(message.dropFirst(20))
        message = Data()
        return kind.flatMap { handle($0, body) }
    }

    private func handle(_ kind: Kind, _ body: Data) -> Event? {
        if kind == .capabilities {
            guard body.count >= 8 else { return nil }
            if Self.number(in: body, at: 0) != 0 { sendCapabilities(askingForTheirs: false) }
            guestCapabilities = Self.number(in: body, at: 4)
            if isOffering { sendClipboard(.grab, [Self.utf8Text]) }
            return nil
        }

        var body = body
        if hasSelections {
            guard body.count >= 4, body[0] == 0 else { return nil }     // text that is only marked
            body = Data(body.dropFirst(4))
        }
        let numbers = stride(from: 0, to: min(body.count, 40) / 4 * 4, by: 4).map { Self.number(in: body, at: $0) }
        switch kind {
        case .grab:
            isOffering = false
            if isShared, numbers.contains(Self.utf8Text) {
                isWaitingForText = true
                sendClipboard(.request, [Self.utf8Text])
            }
        case .request:
            if isOffering, numbers.first == Self.utf8Text { return .wantsText }
            sendClipboard(.clipboard, [0])      // nothing
        case .clipboard:
            guard isWaitingForText, numbers.first == Self.utf8Text else { return nil }
            isWaitingForText = false
            return .copied(QEMUDisplayConnection.text(fromGuest: Data(body.dropFirst(4))))
        case .release, .capabilities:
            break
        }
        return nil
    }

    // MARK: Numbers

    private static func data(_ numbers: [UInt32]) -> Data {
        numbers.reduce(into: Data()) { data, number in
            withUnsafeBytes(of: number.littleEndian) { data.append(contentsOf: $0) }
        }
    }

    private static func number(in data: Data, at offset: Int) -> UInt32 {
        data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    }
}
