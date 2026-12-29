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
    private unowned let qemu: QEMUManager
    private var toolbar: VMWindowToolbar?
    private let onClose: () -> Void

    private var isShuttingDown = false
    /// From then on the window keeps its size if the guest adapts to it
    private var userSizedWindow = false
    /// The guest got a size of its own while the window filled the screen
    private var fitsAfterFullScreen = false
    /// Fits the window once the guest had time to adapt to it instead
    private var fitLater: Task<Void, Never>?
    private var closed = false

    init(_ vm: QEMUVMEntry, socket: String, qemu: QEMUManager, onClose: @escaping () -> Void) throws {
        name = vm.name
        self.qemu = qemu
        view.retina = vm.config.usesRetina
        view.clipboard.isOn = vm.config.sharedClipboard ?? true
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
        toolbar = VMWindowToolbar(kind: "qemu", controls: controls(for: vm), window: window)
        window.center()

        view.onGuestResized = { [weak self] in self?.guestResized(to: $0) }
        view.onDisconnected = { [weak self] in self?.close() }
        view.onCaptureChanged = { [weak self] captured in
            self?.window.subtitle = captured ? "⌃⌥G frees the mouse" : ""
        }
        view.onMouseModeChanged = { [weak self] in self?.toolbar?.offersCapture = !$0 }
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
        fitLater?.cancel()
        view.disconnect()
        window.delegate = nil
        window.close()
        onClose()
    }

    // MARK: Buttons

    private func controls(for vm: QEMUVMEntry) -> VMWindowControls {
        let name = vm.name
        let isOldMac = [.powerPC, .m68k].contains(QEMUArchitecture(rawValue: vm.architecture))
        /// Do something with the VM, and show the result in the main window too
        func change(_ action: @escaping (QEMUVM) throws -> Void) async throws {
            try await QEMUManager.withVM(name, action)
            await qemu.refresh()
        }
        return VMWindowControls(
            vmName: name,
            shutDown: { [weak self] in self?.shutDown() },
            restart: { [weak self] in
                try await change { try $0.reset() }
                self?.isShuttingDown = false
            },
            turnOff: { try await change { try $0.turnOff() } },
            keys: isOldMac ? KeyCombination.forOldMac : KeyCombination.forPC,
            press: { [weak self] in await self?.view.press($0) },
            drives: { [weak self] in self?.entry?.config.opticalDrives ?? [] },
            cables: { [weak self] in self?.entry?.cables ?? [] },
            changeDisc: { drive, path in
                try await change { vm in
                    if let path {
                        _ = try vm.insertDisc(path, drive: drive, newDrive: false, boot: nil)
                    } else {
                        _ = try vm.ejectDisc(drive: drive)
                    }
                }
            },
            connect: { number, isConnected in try await change { try $0.setLink(ofNetwork: number, up: isConnected) } },
            screenshot: { [weak self] in
                guard let self else { throw VMCtlError.vmNotRunning(name) }
                return try self.view.screenshot()
            },
            captureMouse: { [weak self] in
                self?.show()
                self?.view.captureMouse()
            },
            showActualSize: { [weak self] in self?.showActualSize() },
            clipboard: isOldMac ? nil : .init(isOn: { [weak self] in self?.view.clipboard.isOn ?? false },
                                              set: { [weak self] isOn in
                                                  guard let self else { return }
                                                  self.view.clipboard.isOn = isOn
                                                  Task { await self.qemu.setClipboard(self.name, isOn) }
                                              }),
            retina: .init(isOn: { [weak self] in self?.view.retina ?? true },
                          set: { [weak self] isOn in
                              guard let self else { return }
                              Task { await self.qemu.setRetina(self.name, isOn) }
                          }))
    }

    /// The VM as the app last saw it
    private var entry: QEMUVMEntry? { qemu.vms.first { $0.name == name } }

    private func shutDown() {
        // The window stays: the guest may ask about unsaved work
        isShuttingDown = true
        Task { await qemu.stop(name) }
    }

    /// See QEMUConfig.usesRetina. The window follows at once.
    func setRetina(_ isOn: Bool) {
        view.retina = isOn
        if !userSizedWindow { showActualSize() }
    }

    // MARK: Size

    /// As large as the guest's screen, also after the user changed that
    private func showActualSize() {
        userSizedWindow = false
        if view.guestSize.width > 0 { fitWindow(to: view.guestSize) }
    }

    /// A guest that doesn't adapt to the window has a size that was chosen in
    /// the guest, so the window adapts, even if the user changed it before.
    private func guestResized(to pixels: CGSize) {
        fitLater?.cancel()
        guard !window.inLiveResize else { return }      // the user is choosing a size
        if window.styleMask.contains(.fullScreen) {
            fitsAfterFullScreen = !view.guestFollows
        } else if !userSizedWindow {
            fitWindow(to: pixels)
        } else if !view.guestFollows {
            fitOnceSettled()
        }
    }

    /// Never right after the user changed the window: the guest may be about
    /// to adapt.
    private func fitOnceSettled() {
        let wait = view.timeUntilGuestSettled
        guard wait > 0 else { return showActualSize() }
        fitLater = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled, let self else { return }
            self.guestResized(to: self.view.guestSize)
        }
    }

    func windowWillStartLiveResize(_ notification: Notification) { fitLater?.cancel() }


    private func fitWindow(to pixels: CGSize) {
        guard !window.styleMask.contains(.fullScreen), let screen = window.screen else { return }
        let scale = view.retina ? window.backingScaleFactor : 1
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

    func windowDidExitFullScreen(_ notification: Notification) {
        if fitsAfterFullScreen { showActualSize() }
        fitsAfterFullScreen = false
    }

    func window(_ window: NSWindow, willUseFullScreenPresentationOptions
                proposedOptions: NSApplication.PresentationOptions = []) -> NSApplication.PresentationOptions {
        .fullScreenVM
    }

    func windowDidBecomeKey(_ notification: Notification) { view.clipboard.windowIsInFront = true }

    func windowDidResignKey(_ notification: Notification) {
        view.lostFocus()
        view.clipboard.windowIsInFront = false
    }

    // MARK: Closing

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        let question = Self.question(name: name, isShuttingDown: isShuttingDown)
        question.alert.beginSheetModal(for: window) { [weak self] answer in
            let index = answer.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            guard let self, question.choices.indices.contains(index) else { return }
            switch question.choices[index] {
            case .detach: self.close()
            case .cancel: break
            case .turnOff: Task { await self.qemu.turnOff(self.name) }
            case .shutDown: self.shutDown()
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
