import Foundation
import ArgumentParser
import VMCtlKit

// Commands for QEMU VMs, on every platform

/// For commands that only QEMU VMs have
func findQEMUVM(_ name: String) throws -> QEMUVM {
    let ctl = VMCtl()
    if let vm = try ctl.findQEMUVM(name) { return vm }
    if (try? ctl.resolveVMDir(name)) != nil {
        throw VMCtlError.configError("\(name) isn't a QEMU VM")
    }
    throw VMCtlError.vmNotFound(name)
}

struct ShowQEMUCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "qemu-command",
        abstract: "Show the QEMU command that starts a VM, without starting it")

    @Argument(help: "VM name, with its folder (Linux/Gentoo)")
    var name: String

    @Flag(help: "The command for a window rather than VNC")
    var gui = false

    func run() throws {
        let vm = try findQEMUVM(name)
        var builder = try QEMUCommandBuilder(config: vm.config, directory: vm.directory, showsWindow: gui)
        let command = try builder.build()

        print(command.shellLine)
        for helper in command.networkHelpers {
            print("# needs: vmnet-helper --socket \(ShellWords.quote(helper.socket)) "
                + helper.options.joined(separator: " "))
        }
        for warning in command.warnings {
            fputs("Warning: \(warning)\n", stderr)
        }
    }
}

struct Reset: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Restart a running QEMU VM at once, like its reset button")

    @Argument(help: "VM name")
    var name: String

    func run() throws {
        let vm = try findQEMUVM(name)
        try vm.reset()
        print("\(vm.name) restarted")
    }
}

struct Link: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Connect or disconnect a running QEMU VM's network, like its cable (not saved)")

    enum Position: String, EnumerableFlag { case up, down }

    @Argument(help: "VM name")
    var name: String

    @Option(help: "Number of the network interface, from 0")
    var nic = 0

    @Flag(help: "Connect or disconnect it")
    var position: Position

    func run() throws {
        let vm = try findQEMUVM(name)
        try vm.setLink(ofNetwork: nic, up: position == .up)
        print("\(vm.name): net\(nic) \(position == .up ? "connected" : "disconnected")")
    }
}

struct Screenshot: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Save what a running QEMU VM's screen shows as a PNG")

    @Argument(help: "VM name")
    var name: String

    @Option(name: .shortAndLong, help: "PNG file to write")
    var output: String

    func run() throws {
        let path = NSString(string: output).expandingTildeInPath
        try findQEMUVM(name).saveScreenshot(to: URL(fileURLWithPath: path))
    }
}

// MARK: - What start, stop and status do for a QEMU VM

/// Start a VM, either in this process, which then stays until the VM ends, or
/// in one of its own in the background.
/// - window: start it for a window, rather than for VNC
/// - opensWindow: have the app open that window
func startQEMUVM(_ vm: QEMUVM, window: Bool, opensWindow: Bool, inBackground: Bool) throws {
    #if os(Linux)
    prepareNetworks(of: vm)
    #endif
    if inBackground {
        let vmctl = URL(fileURLWithPath: resolveExecutablePath())
        let pid = try vm.startInBackground(window: window, vmctl: vmctl)
        print("\(vm.name) started (PID \(pid))")
        if !window || !hasWindow(vm), let port = vm.config.vncPort { print("  VNC: localhost:\(port)") }
        if opensWindow { openWindow(of: vm) }
    } else {
        try runInThisProcess(vm, window: window, opensWindow: opensWindow)
    }
}

/// Some QEMUs on a Mac can't open a window, and use VNC
private func hasWindow(_ vm: QEMUVM) -> Bool {
    #if os(macOS)
    return vm.program?.hasWindow ?? true
    #else
    return true
    #endif
}

/// The VM runs without its window too, for example when nobody is logged in
/// at the Mac: say so, but go on.
private func openWindow(of vm: QEMUVM) {
    #if os(macOS)
    guard vm.displaySocket != nil else { return }       // QEMU has opened its own
    do {
        try AppRequest.showWindow(of: vm, vmctl: URL(fileURLWithPath: resolveExecutablePath()))
    } catch {
        print("\(vm.name) runs, but its window can't be opened: \(error.localizedDescription)")
        print("  Try again with: vmctl show \(shellQuoted(vm.name))")
    }
    #endif
}

private func runInThisProcess(_ vm: QEMUVM, window: Bool, opensWindow: Bool) throws {
    // Closing the terminal doesn't stop the VM. Control-C and kill shut it
    // down properly, and turn it off the second time.
    signal(SIGHUP, SIG_IGN)
    let handlers = [SIGINT, SIGTERM].map { number in
        stopHandler(for: vm, signal: number)
    }
    defer { handlers.forEach { $0.cancel() } }
    try QEMURunner(vm: vm, showsWindow: window).run(report: { message in
        print(message)
        fflush(stdout)
    }, onReady: {
        if opensWindow { openWindow(of: vm) }
    })
}

private func stopHandler(for vm: QEMUVM, signal number: Int32) -> DispatchSourceSignal {
    signal(number, SIG_IGN)         // or it would end this process
    let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
    var count = 0
    source.setEventHandler {
        count += 1
        try? count == 1 ? vm.pressPowerButton() : vm.turnOff()
    }
    source.resume()
    return source
}

func stopQEMUVM(_ vm: QEMUVM, force: Bool, timeout: Int) throws {
    if force {
        try vm.turnOff()
        _ = vm.waitUntilStopped(timeout: 30)
        print("\(vm.name) turned off")
        return
    }
    print("Asking \(vm.name) to shut down…")
    let shutDown = try vm.stop(timeout: TimeInterval(timeout))
    print(shutDown ? "\(vm.name) stopped" : "\(vm.name) didn't shut down in time and was turned off")
}

func showStatus(of vm: QEMUVM) {
    switch vm.state {
    case .stopped: print("Status:  stopped")
    case .running(let pid): print("Status:  running\nPID:     \(pid)")
    case .shuttingDown(let pid): print("Status:  shutting down\nPID:     \(pid)")
    }
    print("Name:    \(vm.name)")
    print("Kind:    QEMU, \(vm.config.architectureName ?? "x86_64")")
    for (number, network) in (vm.config.networks ?? []).enumerated() {
        let cable = vm.disconnectedNetworks.contains(number) ? ", disconnected" : ""
        print("  net\(number): \(network.mode) \(network.subnet ?? network.bridge ?? ""), MAC \(vm.macAddress(of: network))\(cable)")
    }
}
