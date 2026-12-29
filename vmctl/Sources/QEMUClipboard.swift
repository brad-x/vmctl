import AppKit

/// Shares the Mac's clipboard with the guest of a QEMU VM, as long as the VM's
/// window is in front: the guest shouldn't see what is copied for other apps.
///
/// The Mac's text is offered, and only read once the guest asks for it. macOS
/// tells the user when an app reads the clipboard.
@MainActor
final class QEMUClipboard {
    var connection: QEMUDisplayConnection? { didSet { update() } }
    var isOn: Bool { didSet { update() } }
    var windowIsInFront = false { didSet { if windowIsInFront != oldValue { update() } } }

    private let pasteboard: NSPasteboard
    /// The pasteboard's count when it got the guest's text, which the guest has already
    private var countOfGuestsText = -1
    private var lastCount = -1
    private var watching: Timer?

    init(isOn: Bool, pasteboard: NSPasteboard = .general) {
        self.isOn = isOn
        self.pasteboard = pasteboard
    }

    private var isShared: Bool { isOn && windowIsInFront && connection != nil }

    private func update() {
        watching?.invalidate()
        watching = nil
        guard isShared else {
            connection?.shareClipboard(false, hasText: false)
            return
        }
        offer()
        // There is no notification for it. Another program may copy something,
        // or another device of the user's.
        watching = .scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.pasteboard.changeCount != self.lastCount else { return }
                self.offer()
            }
        }
    }

    private func offer() {
        lastCount = pasteboard.changeCount
        let isNew = lastCount != countOfGuestsText
        connection?.shareClipboard(true, hasText: isNew && pasteboard.availableType(from: [.string]) != nil)
    }

    func guestWantsText() {
        guard isShared, let text = pasteboard.string(forType: .string) else { return }
        connection?.send(clipboardText: text)
    }

    func guestCopied(_ text: String) {
        guard isShared, !text.isEmpty else { return }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        countOfGuestsText = pasteboard.changeCount
        lastCount = countOfGuestsText
    }
}
