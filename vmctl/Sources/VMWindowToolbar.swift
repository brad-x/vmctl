import AppKit
import IOSurface
import UniformTypeIdentifiers

/// What the buttons in the title bar of a VM's window do. QEMU and
/// Virtualization VMs each fill in what they can; nil leaves a button out.
struct VMWindowControls {
    struct Cable {
        /// Its place in the VM's settings, from 0
        let number: Int
        let name: String
        let isConnected: Bool
    }

    struct Switch {
        let isOn: () -> Bool
        let set: (Bool) -> Void
    }

    let vmName: String

    let shutDown: () -> Void
    let restart: () async throws -> Void
    let turnOff: () async throws -> Void

    let keys: [KeyCombination]
    let press: (KeyCombination) async -> Void

    /// These two are read each time a menu opens
    let drives: () -> [OpticalDrive]
    let cables: () -> [Cable]
    /// - path: nil to eject the disc
    let changeDisc: (_ drive: Int, _ path: String?) async throws -> Void
    let connect: (_ cable: Int, _ isConnected: Bool) async throws -> Void

    let screenshot: () async throws -> CGImage

    /// Give the mouse to the guest
    var captureMouse: (() -> Void)?
    var showActualSize: (() -> Void)?
    var clipboard: Switch?
    var retina: Switch?
}

/// The buttons in the title bar of a VM's window
@MainActor
final class VMWindowToolbar: NSObject, NSToolbarDelegate, NSMenuDelegate {
    private enum Button: String, CaseIterable {
        case power, keys, discs, network, screenshot, captureMouse, view

        var identifier: NSToolbarItem.Identifier { .init(rawValue) }
    }

    private let controls: VMWindowControls
    private weak var window: NSWindow?
    /// Whose menu it is, by the menu
    private var buttons: [NSMenu: Button] = [:]
    private var captureItem: NSToolbarItem?

    /// Only guests that can't take the pointer's position need it
    var offersCapture = false { didSet { captureItem?.isHidden = !offersCapture } }

    /// - kind: windows of the same kind have the same buttons, and share how
    ///   the user arranged them
    init(kind: String, controls: VMWindowControls, window: NSWindow) {
        self.controls = controls
        self.window = window
        super.init()
        let toolbar = NSToolbar(identifier: "vmctl.window.\(kind)")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = true
        toolbar.autosavesConfiguration = true
        window.toolbar = toolbar
        window.toolbarStyle = .unifiedCompact
    }

    // MARK: Buttons

    private var available: [Button] {
        Button.allCases.filter { $0 != .captureMouse || controls.captureMouse != nil }
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Button.power.identifier, .flexibleSpace] + available.filter { $0 != .power }.map(\.identifier)
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        available.map(\.identifier) + [.space, .flexibleSpace]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar inserted: Bool) -> NSToolbarItem? {
        guard let button = Button(rawValue: identifier.rawValue) else { return nil }
        switch button {
        case .power:
            let item = menuItem(button, "Power", symbol: "power", help: "Shut down, restart or turn off")
            item.isNavigational = true          // before the window's title
            return item
        case .keys:
            return menuItem(button, "Send Keys", symbol: "keyboard", help: "Press keys that macOS keeps to itself")
        case .discs:
            return menuItem(button, "Discs", symbol: "opticaldisc", help: "Insert or eject discs")
        case .network:
            return menuItem(button, "Network", symbol: "network", help: "Connect or disconnect the network")
        case .view:
            return menuItem(button, "View", symbol: "macwindow", help: "Size of the window")
        case .screenshot:
            return actionItem(button, "Screenshot", symbol: "camera", action: #selector(takeScreenshot),
                              help: "Save a picture of the screen. With Option: copy it")
        case .captureMouse:
            let item = actionItem(button, "Capture Mouse", symbol: "cursorarrow.rays", action: #selector(captureMouse),
                                  help: "Give the mouse to the guest. Control-Option-G gets it back")
            // The last to go when a window is too narrow for all: a small guest
            // screen is just where it's needed
            item.visibilityPriority = .high
            if inserted {
                captureItem = item
                item.isHidden = !offersCapture
            }
            return item
        }
    }

    private func menuItem(_ button: Button, _ label: String, symbol: String, help: String) -> NSToolbarItem {
        let item = NSMenuToolbarItem(itemIdentifier: button.identifier)
        let menu = NSMenu(title: label)
        menu.autoenablesItems = false
        menu.delegate = self
        buttons[menu] = button
        item.menu = menu
        describe(item, label, symbol: symbol, help: help)
        return item
    }

    private func actionItem(_ button: Button, _ label: String, symbol: String, action: Selector,
                            help: String) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: button.identifier)
        item.isBordered = true
        item.target = self
        item.action = action
        describe(item, label, symbol: symbol, help: help)
        return item
    }

    private func describe(_ item: NSToolbarItem, _ label: String, symbol: String, help: String) {
        item.label = label
        item.paletteLabel = label
        item.toolTip = help
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
    }

    // MARK: Menus

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        switch buttons[menu] {
        case .power: addPowerItems(to: menu)
        case .keys: addKeyItems(to: menu)
        case .discs: addDiscItems(to: menu)
        case .network: addNetworkItems(to: menu)
        case .view: addViewItems(to: menu)
        case .screenshot, .captureMouse, nil: break
        }
    }

    private func addPowerItems(to menu: NSMenu) {
        menu.addItem(ActionMenuItem("Shut Down") { [controls] in controls.shutDown() })
        menu.addItem(.separator())
        menu.addItem(ActionMenuItem("Restart…") { [weak self, controls] in
            self?.confirm("Restart “\(controls.vmName)” now?", button: "Restart", controls.restart)
        })
        menu.addItem(ActionMenuItem("Turn Off…") { [weak self, controls] in
            self?.confirm("Turn off “\(controls.vmName)” now?", button: "Turn Off", controls.turnOff)
        })
    }

    private func addKeyItems(to menu: NSMenu) {
        for (number, keys) in controls.keys.enumerated() {
            if number > 0, keys.startsGroup { menu.addItem(.separator()) }
            menu.addItem(ActionMenuItem(keys.name) { [controls] in Task { await controls.press(keys) } })
        }
    }

    private func addDiscItems(to menu: NSMenu) {
        let drives = controls.drives()
        if drives.isEmpty { menu.addItem(note("No drives")) }
        for drive in drives {
            if drive.drive > 0 { menu.addItem(.separator()) }
            let disc = drive.path.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "Empty"
            menu.addItem(note(drives.count == 1 ? disc : "Drive \(drive.drive + 1): \(disc)"))
            menu.addItem(ActionMenuItem(drive.path == nil ? "Insert Disc…" : "Change Disc…") { [weak self] in
                self?.chooseDisc(for: drive)
            })
            let eject = ActionMenuItem("Eject") { [weak self, controls] in
                self?.run { try await controls.changeDisc(drive.drive, nil) }
            }
            eject.isEnabled = drive.path != nil
            menu.addItem(eject)
        }
    }

    private func chooseDisc(for drive: OpticalDrive) {
        guard let window else { return }
        let panel = NSOpenPanel.forDisc(insteadOf: drive.path)
        panel.beginSheetModal(for: window) { [weak self, controls] answer in
            guard answer == .OK, let disc = panel.url else { return }
            self?.run { try await controls.changeDisc(drive.drive, disc.path) }
        }
    }

    private func addNetworkItems(to menu: NSMenu) {
        let cables = controls.cables()
        menu.addItem(note(cables.isEmpty ? "No network" : "Connected"))
        for cable in cables {
            let item = ActionMenuItem(cable.name) { [weak self, controls] in
                self?.run { try await controls.connect(cable.number, !cable.isConnected) }
            }
            item.state = cable.isConnected ? .on : .off
            menu.addItem(item)
        }
    }

    private func addViewItems(to menu: NSMenu) {
        let isFullScreen = window?.styleMask.contains(.fullScreen) == true
        if let showActualSize = controls.showActualSize {
            let item = ActionMenuItem("Actual Size", action: showActualSize)
            item.isEnabled = !isFullScreen
            menu.addItem(item)
        }
        if let retina = controls.retina {
            let isOn = retina.isOn()
            let item = ActionMenuItem("Retina") { retina.set(!isOn) }
            item.state = isOn ? .on : .off
            item.toolTip = "One pixel of the guest for each of the screen's"
            menu.addItem(item)
        }
        if let clipboard = controls.clipboard {
            let isOn = clipboard.isOn()
            let item = ActionMenuItem("Shared Clipboard") { clipboard.set(!isOn) }
            item.state = isOn ? .on : .off
            item.toolTip = "While this window is in front. The guest needs SPICE's agent, spice-vdagent on Linux"
            menu.addItem(item)
        }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        menu.addItem(ActionMenuItem(isFullScreen ? "Exit Full Screen" : "Enter Full Screen") { [weak self] in
            self?.window?.toggleFullScreen(nil)
        })
    }

    /// A line that only says something
    private func note(_ text: String) -> NSMenuItem {
        let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    // MARK: Actions

    @objc private func captureMouse() { controls.captureMouse?() }

    @objc private func takeScreenshot() {
        let copy = NSApp.currentEvent?.modifierFlags.contains(.option) == true
        run { [weak self, controls] in
            let picture = NSBitmapImageRep(cgImage: try await controls.screenshot())
            guard let png = picture.representation(using: .png, properties: [:]) else {
                throw VMCtlError.configError("cannot make a PNG of the screen")
            }
            if copy {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setData(png, forType: .png)
            } else {
                try await self?.save(png)
            }
        }
    }

    private func save(_ png: Data) async throws {
        guard let window else { return }
        let time = Date().formatted(.verbatim("\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) at \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)).\(minute: .twoDigits).\(second: .twoDigits)",
                                             timeZone: .current, calendar: .current))
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "\(controls.vmName.split(separator: "/").last ?? "VM") \(time).png"
        guard await panel.beginSheetModal(for: window) == .OK, let file = panel.url else { return }
        try png.write(to: file)
    }

    /// Ask before something that loses what the guest hasn't saved.
    private func confirm(_ question: String, button: String, _ action: @escaping () async throws -> Void) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = question
        alert.informativeText = "This doesn't wait for the guest, which loses what it hasn't saved."
        alert.addButton(withTitle: button).hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: window) { [weak self] answer in
            if answer == .alertFirstButtonReturn { self?.run(action) }
        }
    }

    /// Do something, and show in the window what went wrong.
    private func run(_ action: @escaping () async throws -> Void) {
        Task {
            do {
                try await action()
            } catch {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "That didn't work"
                alert.informativeText = error.localizedDescription
                if let window, window.isVisible { await alert.beginSheetModal(for: window) } else { alert.runModal() }
            }
        }
    }
}

/// A menu item that runs a closure
private final class ActionMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, action handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(choose), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("not used") }

    @objc private func choose() { handler() }
}

extension NSOpenPanel {
    /// To choose a disc image, starting where the drive's current one is
    static func forDisc(insteadOf current: String?) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["iso", "img", "dmg", "cdr", "toast"]
            .compactMap { UTType(filenameExtension: $0) }
        panel.canChooseDirectories = false
        panel.message = "Choose a disc image"
        if let current {
            panel.directoryURL = URL(fileURLWithPath: current).deletingLastPathComponent()
        }
        return panel
    }
}

extension IOSurface {
    /// A copy of the picture in it. Many guests leave the byte for its
    /// opacity at 0, which would make all of it transparent.
    func picture() -> CGImage? {
        let area = CGRect(x: 0, y: 0, width: width, height: height)
        return CIContext().createCGImage(CIImage(ioSurface: self).settingAlphaOne(in: area), from: area)
    }
}

extension NSApplication.PresentationOptions {
    /// Full screen for a VM: the title bar comes down with the menu bar
    static let fullScreenVM: Self = [.fullScreen, .autoHideToolbar, .autoHideMenuBar, .autoHideDock]
}
