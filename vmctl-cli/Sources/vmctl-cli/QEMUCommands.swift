import Foundation
import ArgumentParser
import VMCtlKit

// Commands for QEMU VMs, on every platform

struct ShowQEMUCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "qemu-command",
        abstract: "Show the QEMU command that starts a VM, without starting it")

    @Argument(help: "VM name, with its folder (Linux/Gentoo)")
    var name: String

    @Flag(help: "The command for a window rather than VNC")
    var gui = false

    func run() throws {
        let vmctl = VMCtl()
        let config = try vmctl.loadQEMUConfig(name)
        var builder = try QEMUCommandBuilder(
            config: config, directory: VMCtl.vmctlHome.appendingPathComponent(name), showsWindow: gui)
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
