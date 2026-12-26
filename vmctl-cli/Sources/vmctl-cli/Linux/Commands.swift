import ArgumentParser
import VMCtlKit

// Linux has QEMU VMs only. The commands are the same as on macOS, without the
// options for Virtualization.framework VMs.

let platformCommands: [ParsableCommand.Type] = [
    Start.self, Stop.self, Reset.self, Status.self, List.self, ShowQEMUCommand.self,
]

private func findVM(_ name: String) throws -> QEMUVM {
    guard let vm = try VMCtl().findQEMUVM(name) else { throw VMCtlError.vmNotFound(name) }
    return vm
}

struct Start: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Start a VM (runs in foreground with --gui, background otherwise)")

    @Argument(help: "VM name, with its folder if there are several (Linux/Gentoo)")
    var name: String

    @Flag(help: "Show the VM in a window (runs in foreground)")
    var gui = false

    @Flag(help: "With --gui: return once the VM runs")
    var detach = false

    @Flag(help: .hidden)
    var foreground = false

    func run() throws {
        try startQEMUVM(findVM(name), window: gui, inBackground: !foreground && (detach || !gui))
    }
}

struct Stop: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Shut a running VM down")

    @Argument(help: "VM name")
    var name: String

    @Flag(help: "Turn it off at once")
    var force = false

    @Option(help: "Seconds to wait for it to shut down before turning it off (default: 120)")
    var timeout: Int?

    func run() throws {
        try stopQEMUVM(findVM(name), force: force, timeout: timeout)
    }
}

struct Status: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show whether a VM runs, and its networks")

    @Argument(help: "VM name")
    var name: String

    func run() throws {
        showStatus(of: try findVM(name))
    }
}
