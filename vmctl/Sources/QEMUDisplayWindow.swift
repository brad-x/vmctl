import AppKit

/// The window of a QEMU VM. It can be closed and opened again while the VM
/// runs: see QEMUManager.showDisplay
@MainActor
final class QEMUDisplayWindow: NSObject, NSWindowDelegate {
    /// What the user chose when closing the window of a running VM
    enum Choice { case detach, shutDown, turnOff, cancel }

    private let name: String
    private let window: NSWindow
    private let view = QEMUDisplayView(frame: NSRect(x: 0, y: 0, width: 960, height: 600))
    /// Shut the VM down (true) or turn it off
    private let stop: (_ gently: Bool) -> Void
    private let onClose: () -> Void

    private var isShuttingDown = false
    /// From then on the window keeps its size, and the guest adapts
    private var userSizedWindow = false
    private var closed = false
    private let retina: Bool

    /// - retina: see QEMUConfig.usesRetina
    init(name: String, socket: String, retina: Bool = true, stop: @escaping (Bool) -> Void, onClose: @escaping () -> Void) throws {
        self.name = name
        self.retina = retina
        view.retina = retina
        self.stop = stop
        self.onClose = onClose
        window = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable, .resizable, .miniaturizable],
                          backing: .buffered, defer: false)
        super.init()

        window.isReleasedWhenClosed = false
        window.title = name
        window.contentView = view
        window.contentMinSize = NSSize(width: 320, height: 200)
        window.collectionBehavior = .fullScreenPrimary
        window.delegate = self
        window.center()

        view.onGuestResized = { [weak self] in self?.guestResized(to: $0) }
        view.onDisconnected = { [weak self] in self?.close() }
        view.onCaptureChanged = { [weak self] captured in
            self?.window.subtitle = captured ? "Press Control-Option-G to release the mouse" : ""
        }
        try view.connect(to: socket)
        show()
    }

    func show() {
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
    }

    private func close() {
        guard !closed else { return }
        closed = true
        view.disconnect()
        window.delegate = nil
        window.close()
        onClose()
    }

    // MARK: Size

    private func guestResized(to pixels: CGSize) {
        guard !userSizedWindow, !window.styleMask.contains(.fullScreen), let screen = window.screen else { return }
        let scale = retina ? window.backingScaleFactor : 1
        var size = NSSize(width: pixels.width / scale, height: pixels.height / scale)
        let room = window.contentRect(forFrameRect: screen.visibleFrame).size
        let shrink = min(1, room.width / size.width, room.height / size.height)
        size = NSSize(width: size.width * shrink, height: size.height * shrink)
        guard size != view.frame.size else { return }

        // The top left corner stays where it is
        let top = window.frame.maxY
        window.setContentSize(size)
        window.setFrameTopLeftPoint(NSPoint(x: window.frame.minX, y: top))
        window.setFrame(window.constrainFrameRect(window.frame, to: screen), display: true)
    }

    func windowDidEndLiveResize(_ notification: Notification) { userSizedWindow = true }
    func windowDidResignKey(_ notification: Notification) { view.lostFocus() }

    // MARK: Closing

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        let question = Self.question(name: name, isShuttingDown: isShuttingDown)
        question.alert.beginSheetModal(for: window) { [weak self] answer in
            let index = answer.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            guard let self, question.choices.indices.contains(index) else { return }
            switch question.choices[index] {
            case .detach: self.close()
            case .cancel: break
            case .turnOff: self.stop(false)
            case .shutDown:
                // The window stays: the guest may ask about unsaved work
                self.isShuttingDown = true
                self.stop(true)
            }
        }
        return false
    }

    static func question(name: String, isShuttingDown: Bool) -> (alert: NSAlert, choices: [Choice]) {
        let alert = NSAlert()
        if isShuttingDown {
            alert.messageText = "“\(name)” is shutting down."
            alert.informativeText = "You can leave it to finish in the background, or turn it off now. "
                + "Turning it off loses what the guest hasn't saved."
        } else {
            alert.messageText = "“\(name)” is still running."
            alert.informativeText = "You can shut it down, or detach and leave it running in the background."
        }
        let choices: [Choice] = [.detach, isShuttingDown ? .turnOff : .shutDown, .cancel]
        for choice in choices {
            switch choice {
            case .detach: alert.addButton(withTitle: "Detach")
            case .shutDown: alert.addButton(withTitle: "Shut Down")
            case .turnOff: alert.addButton(withTitle: "Turn Off").hasDestructiveAction = true
            case .cancel: alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
            }
        }
        return (alert, choices)
    }
}
