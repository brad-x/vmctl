import Foundation
import AppKit
import Combine

// MARK: - Model

/// A QEMU VM as the app shows it: its settings, and what it was doing when we
/// last looked.
struct QEMUVMEntry: Identifiable, Equatable {
    let vm: QEMUVM
    let state: QEMUVM.State
    /// The numbers of the network interfaces whose cable is out
    let disconnectedNetworks: [Int]
    /// The IP addresses of the running guest that are known, by MAC address
    let addresses: [String: String]
    /// The QEMU that runs it, or will; nil if there is none
    let program: QEMUProgram?

    init(_ vm: QEMUVM) {
        self.vm = vm
        state = vm.state
        disconnectedNetworks = vm.disconnectedNetworks
        addresses = vm.isRunning ? vm.ipAddresses() : [:]
        program = vm.program
    }

    /// Its path below ~/.vmctl: "Classic/MacOS 9"
    var name: String { vm.name }
    var config: QEMUConfig { vm.config }

    /// Sidebar selection tag; prefixed so it can't collide with a
    /// Virtualization-framework VM of the same name.
    var id: String { Self.tag(for: name) }
    static func tag(for name: String) -> String { "qemu:" + name }

    /// Last part of the path ("MacOS 9")
    var leafName: String { vm.directory.lastPathComponent }
    /// The folder it's in ("Classic"), nil at the top level
    var folder: String? { VMCtl.folder(of: vm.directory) }

    /// Also while QEMU is finishing after the guest has shut down
    var isRunning: Bool { state != .stopped }

    var isShuttingDown: Bool {
        if case .shuttingDown = state { return true }
        return false
    }

    var pid: Int? {
        switch state {
        case .stopped: return nil
        case .running(let pid), .shuttingDown(let pid): return pid
        }
    }

    /// Whether it was started for a window of vmctl's own, open or not
    var hasOwnWindow: Bool { vm.displaySocket != nil }

    /// Whether a QEMU runs it that shows it in its own way, so that vmctl
    /// can't manage the window
    var isExternal: Bool { !hasOwnWindow && program?.isExternal == true }

    var cables: [VMWindowControls.Cable] {
        (config.networks ?? []).enumerated().filter { $0.element.mode != "none" }.map { number, network in
            let place = network.mode == "bridged" ? "Bridged to \(network.bridge ?? "?")" : "Shared, \(network.subnet ?? "?")"
            return .init(number: number, name: place, isConnected: !disconnectedNetworks.contains(number))
        }
    }

    /// QEMU's name for it, also one that vmctl can't run
    var architecture: String { config.architectureName ?? QEMUArchitecture.x86.rawValue }

    /// The HybridHypervisor engine runs PC guests on Apple silicon.
    var hybridEngineApplies: Bool {
        Host.isAppleSilicon && architecture == QEMUArchitecture.x86.rawValue
    }
}

enum Host {
    /// Apple silicon, also when this app runs under Rosetta (where
    /// #if arch(arm64) would say otherwise).
    static let isAppleSilicon: Bool = {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("hw.optional.arm64", &value, &size, nil, 0) == 0 && value == 1
    }()

    static var architecture: QEMUArchitecture { isAppleSilicon ? .arm : .x86 }
}

// MARK: - View model

@MainActor
class QEMUManager: ObservableObject {
    @Published var vms: [QEMUVMEntry] = []
    /// Called with (old path, new path) after a VM or folder moved, so the
    /// selection can follow it.
    var onMoved: ((String, String) -> Void)?
    @Published var actionInProgress: String?
    @Published var lastError: String?
    /// Whether QEMU is installed, to create VMs
    @Published var available = true

    func refresh() async {
        let (list, installed) = await inBackground {
            (VMCtl().qemuVMs().map(QEMUVMEntry.init),
             QEMUArchitecture.allCases.contains {
                 ThisComputer().findProgram("qemu-system-\($0.rawValue)") != nil
             })
        }
        if list != vms { vms = list }
        if installed != available { available = installed }
    }

    func vm(tag: String?) -> QEMUVMEntry? {
        guard let tag else { return nil }
        return vms.first { $0.id == tag }
    }

    /// Do something with a VM, showing progress and errors. Returns whether it
    /// worked.
    @discardableResult
    func perform(_ name: String, _ action: @escaping (QEMUVM) throws -> Void) async -> Bool {
        await perform(name) { try await Self.withVM(name, action) }
    }

    /// The same for an action that finds the VM itself: see withVM
    @discardableResult
    func perform(_ name: String, _ action: () async throws -> Void) async -> Bool {
        actionInProgress = name
        lastError = nil
        defer { actionInProgress = nil }
        do {
            try await action()
        } catch {
            lastError = error.localizedDescription
        }
        let worked = lastError == nil
        await refresh()
        return worked
    }

    /// Run an action on a VM in the background, with the settings it has now.
    static func withVM<Result>(_ name: String,
                               _ action: @escaping (QEMUVM) throws -> Result) async throws -> Result {
        try await inBackground {
            guard let vm = try VMCtl().findQEMUVM(name) else { throw VMCtlError.vmNotFound(name) }
            return try action(vm)
        }
    }

    // MARK: Actions

    func start(_ name: String, window: Bool) async {
        let started = await perform(name) { vm in
            guard let vmctl = Bundle.main.url(forAuxiliaryExecutable: "vmctl-cli") else {
                throw VMCtlError.configError("vmctl-cli is missing in this app: install it again")
            }
            _ = try vm.startInBackground(window: window, vmctl: vmctl)
        }
        if started, window, let vm = vms.first(where: { $0.name == name }), vm.hasOwnWindow {
            showDisplay(vm)
        }
    }

    /// Asks the guest to shut down, and turns it off after two minutes.
    func stop(_ name: String) async {
        await perform(name) { try $0.stop() }
    }

    func turnOff(_ name: String) async {
        await perform(name) { vm in
            try vm.turnOff()
            _ = vm.waitUntilStopped(timeout: 10)
        }
    }

    func reset(_ name: String) async {
        await perform(name) { try $0.reset() }
    }

    func move(_ name: String, to newName: String) async {
        if await perform(name, { try $0.move(to: newName) }) { onMoved?(name, newName) }
    }

    static func screenshot(_ name: String) async -> NSImage? {
        try? await withVM(name) { vm in
            let file = FileManager.default.temporaryDirectory
                .appendingPathComponent("vmctl-screen-\(UUID().uuidString).png")
            defer { try? FileManager.default.removeItem(at: file) }
            try vm.saveScreenshot(to: file)
            return try NSImage(data: Data(contentsOf: file))
        }
    }

    /// The windows of VMs started for one of ours; closed ones aren't here
    private var windows: [String: QEMUDisplayWindow] = [:]

    /// Show the VM's window: ours, which may have been closed since the VM
    /// started, or the one QEMU made itself.
    func showDisplay(_ vm: QEMUVMEntry) {
        if let window = windows[vm.name] {
            window.show()
        } else if let socket = vm.vm.displaySocket {
            openWindow(vm, socket: socket)
        } else if let pid = vm.pid, let app = NSRunningApplication(processIdentifier: pid_t(pid)) {
            app.activate()
        } else if let port = vm.config.vncPort {
            lastError = "\(vm.name) has no window: it is shown over VNC, on localhost:\(port)"
        } else {
            lastError = "\(vm.name) has no window: start it with one to get it"
        }
    }

    /// The same for a VM that the vmctl command asks for, which may have
    /// started since the last refresh.
    func showDisplay(ofVMAt directory: URL) async throws {
        await refresh()
        let path = directory.resolvingSymlinksInPath().path
        guard let vm = vms.first(where: { $0.vm.directory.resolvingSymlinksInPath().path == path }) else {
            throw VMCtlError.vmNotFound(directory.lastPathComponent)
        }
        guard vm.isRunning else { throw VMCtlError.vmNotRunning(vm.name) }
        lastError = nil
        showDisplay(vm)
        if let lastError { throw VMCtlError.configError(lastError) }
        NSApp.activate()
    }

    /// Show each pixel of the guest as one of a Retina screen, or not: from
    /// now on, and in the VM's window if it's open.
    func setRetina(_ name: String, _ isOn: Bool) async {
        let worked = await perform(name) { vm in
            var settings = QEMUSettings()
            settings.displayType = vm.config.displayType(setting: "retina", to: isOn ? "on" : "off")
            try vm.change(settings, evenIfRunning: true) { _ in }
        }
        if worked { windows[name]?.setRetina(isOn) }
    }

    /// The VM's window does it already: this is for the next time.
    func setClipboard(_ name: String, _ isOn: Bool) async {
        await perform(name) { vm in
            var settings = QEMUSettings()
            settings.sharedClipboard = isOn
            try vm.change(settings, evenIfRunning: true) { _ in }
        }
    }

    private func openWindow(_ vm: QEMUVMEntry, socket: String) {
        let name = vm.name
        do {
            windows[name] = try QEMUDisplayWindow(vm, socket: socket, qemu: self, onClose: { [weak self] in
                self?.windows[name] = nil
                Task { await self?.refresh() }
            })
        } catch {
            lastError = error.localizedDescription
        }
    }
}

/// Run something that takes a while without stopping the app's windows.
func inBackground<Result>(_ work: @escaping () throws -> Result) async throws -> Result {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            continuation.resume(with: Swift.Result { try work() })
        }
    }
}

func inBackground<Result>(_ work: @escaping () -> Result) async -> Result {
    await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            continuation.resume(returning: work())
        }
    }
}
