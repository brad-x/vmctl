import AppKit
import ScreenCaptureKit
import Virtualization

// The buttons in the window of a Virtualization VM

extension VMManager {
    func controls(_ name: String, _ running: RunningVM, _ view: VZVirtualMachineView) -> VMWindowControls {
        let vmctl = VMCtl()
        let isMacOS = vms.first { $0.name == name }?.os == "macos"
        /// The settings as they are now
        func config() -> VMConfig? {
            try? vmctl.loadConfig(vmctl.resolveVMDir(name).appendingPathComponent("vm.yaml"))
        }
        return VMWindowControls(
            vmName: name,
            shutDown: { [weak self] in Task { await self?.stop(name) } },
            restart: { [weak self] in try await self?.restart(name) },
            turnOff: { [weak self] in
                try await vmctl.forceStop(name: name)
                await self?.refresh()
            },
            keys: isMacOS ? KeyCombination.forMacOS : KeyCombination.forPC,
            press: { [weak view] in await view?.press($0) },
            drives: { config()?.opticalDriveList ?? [] },
            cables: { [weak running] in
                (config()?.networks ?? []).enumerated().map { number, network in
                    let place = network.interface.map { "Bridged to \($0)" } ?? network.mode.capitalized
                    return .init(number: number, name: "\(network.name): \(place)",
                                 isConnected: running?.isConnected(network: number) ?? true)
                }
            },
            changeDisc: { [weak self] drive, path in
                if let path {
                    try await vmctl.insertDisc(name: name, path: path, drive: drive)
                } else {
                    try await vmctl.ejectDisc(name: name, drive: drive)
                }
                await self?.refresh()
            },
            connect: { [weak running] number, isConnected in
                try running?.setLink(ofNetwork: number, up: isConnected)
            },
            screenshot: { [weak view] in
                guard let view else { throw VMCtlError.vmNotRunning(name) }
                return try await view.screenshot()
            },
            // Without a size of its own, the guest's screen follows the window
            showActualSize: displaySize(of: name).map { size in
                { [weak view] in view?.window?.setContentSize(view?.convertFromBacking(size) ?? size) }
            },
            clipboard: running.clipboard == nil ? nil : .init(
                isOn: { config()?.vm.clipboard ?? true },
                set: { [weak self] isOn in self?.setClipboard(name, isOn) }))
    }
}

extension VZVirtualMachineView {
    /// Press keys that macOS would keep, and release them again.
    func press(_ combination: KeyCombination) async {
        let (press, release) = combination.events(in: window)
        press.forEach(handle)
        try? await Task.sleep(for: KeyCombination.duration)
        release.forEach(handle)
    }

    private func handle(_ event: NSEvent) {
        switch event.type {
        case .keyDown: keyDown(with: event)
        case .keyUp: keyUp(with: event)
        default: flagsChanged(with: event)
        }
    }

    /// Virtualization has no way to ask for the guest's screen, so this is a
    /// picture of the window without its title bar. An app may take pictures of
    /// its own windows without the user's permission to record the screen.
    func screenshot() async throws -> CGImage {
        let content = try await SCShareableContent.currentProcess
        guard let window, let shared = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else {
            throw VMCtlError.configError("the VM's window isn't on the screen")
        }
        let settings = SCStreamConfiguration()
        settings.sourceRect = CGRect(x: 0, y: window.frame.height - frame.height, width: frame.width, height: frame.height)
        let pixels = convertToBacking(frame.size)
        settings.width = Int(pixels.width)
        settings.height = Int(pixels.height)
        settings.showsCursor = false
        settings.backgroundColor = .black       // behind the window's round corners
        return try await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(desktopIndependentWindow: shared), configuration: settings)
    }
}
