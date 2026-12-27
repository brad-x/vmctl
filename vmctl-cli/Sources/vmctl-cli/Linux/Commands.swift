import Foundation
import ArgumentParser
import VMCtlKit

// Linux has QEMU VMs only, and networks that vmctl makes for them.
let platformCommands: [ParsableCommand.Type] = sharedCommands + [NetworkCommand.self]

struct NetworkCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "network",
        abstract: "Manage the networks that VMs on this computer share",
        discussion: """
            A VM with a shared network gets one on its subnet by itself, so these commands are only \
            needed for networks with a name or without NAT and DHCP, and to remove one.
            """,
        subcommands: [
            ListNetworks.self, ShowNetwork.self, CreateNetwork.self, ImportNetwork.self,
            EnsureNetwork.self, ReloadNetwork.self, DeleteNetwork.self,
        ])
}

// MARK: - Looking

struct ListNetworks: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list", abstract: "List the networks")

    func run() throws {
        let networks = try HostNetworkList().all()
        guard !networks.isEmpty else { return }
        let widths = [18, 17, 20, 5, 6, 0]
        func printRow(_ texts: [String]) { print(zip(texts, widths).map { pad($0, $1) }.joined()) }
        printRow(["NAME", "BRIDGE", "SUBNET", "NAT", "DHCP", "STATE"])
        for network in networks {
            printRow([network.name, network.bridge, network.subnet, network.nat ? "yes" : "no",
                      network.dhcp ? "yes" : "no",
                      HostNetworkSetup.bridgeExists(network.bridge) ? "up" : "down"])
        }
    }
}

struct ShowNetwork: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "show", abstract: "Show one network")

    @Argument(help: "Network name")
    var name: String

    func run() throws {
        let network = try HostNetworkList().find(name)
        print("Name:    \(network.name)")
        print("State:   \(HostNetworkSetup.bridgeExists(network.bridge) ? "up" : "down")")
        print("Bridge:  \(network.bridge)")
        print("Subnet:  \(network.subnet)")
        print("Gateway: \(network.gateway)")
        print("NAT:     \(network.nat ? "yes" : "no")")
        let dhcp = HostNetworkSetup.dhcpIsRunning(network.bridge) ? "yes, running" : "yes, but not running"
        print("DHCP:    \(network.dhcp ? dhcp : "no")")
    }
}

// MARK: - Changing, as root

struct NewNetworkOptions: ParsableArguments {
    @Argument(help: "Network name")
    var name: String

    @Option(help: "Name of the bridge interface, e.g. lab-br0")
    var bridge: String

    @Option(help: "Subnet, e.g. 10.0.40.0/24")
    var subnet: String

    @Option(help: "This computer's address on it (default: the first one)")
    var gateway: String?

    @Flag(help: "Let the VMs out to other networks through this computer")
    var nat = false

    @Flag(help: "Give the VMs addresses, with dnsmasq")
    var dhcp = false

    func create(adoptingBridge: Bool) throws {
        let network = try HostNetwork(name: name, bridge: bridge, subnet: subnet, gateway: gateway,
                                      nat: nat, dhcp: dhcp)
        try runAsRoot()
        try HostNetworkSetup(report: printError).create(network, adoptingBridge: adoptingBridge)
        print("\(name) is up, on bridge \(bridge)")
    }
}

struct CreateNetwork: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "create", abstract: "Create a network")

    @OptionGroup var options: NewNetworkOptions

    func run() throws { try options.create(adoptingBridge: false) }
}

struct ImportNetwork: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "import", abstract: "Use a bridge that this computer has already")

    @OptionGroup var options: NewNetworkOptions

    func run() throws { try options.create(adoptingBridge: true) }
}

struct EnsureNetwork: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "ensure",
        abstract: "Make sure that there is a network on a subnet, and print its bridge",
        discussion: "This is what a VM's start does. A new network has NAT and DHCP.")

    @Option(help: "Subnet, e.g. 10.0.40.0/24")
    var subnet: String

    func run() throws {
        try runAsRoot()
        print(try HostNetworkSetup(report: printError).ensure(subnet: subnet).bridge)
    }
}

struct ReloadNetwork: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "reload", abstract: "Set a network up again, to repair it")

    @Argument(help: "Network name")
    var name: String

    func run() throws {
        try runAsRoot()
        try HostNetworkSetup(report: printError).reload(name)
        print("\(name) is up")
    }
}

struct DeleteNetwork: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "delete", abstract: "Remove a network")

    @Argument(help: "Network name")
    var name: String

    @Flag(help: "Even if VMs are using it")
    var force = false

    func run() throws {
        try runAsRoot()
        try HostNetworkSetup(report: printError).delete(name, force: force)
        print("\(name) is gone")
    }
}

private func printError(_ message: String) { fputs(message + "\n", stderr) }

/// Start this command again with sudo, unless we are root already.
private func runAsRoot() throws {
    guard geteuid() != 0 else { return }
    let command = ["sudo", resolveExecutablePath()] + CommandLine.arguments.dropFirst()
    var arguments = command.map { strdup($0) }
    arguments.append(nil)
    execvp("sudo", arguments)           // only returns if it can't
    throw VMCtlError.configError("this takes root, and there is no sudo here")
}

// MARK: - Before a VM starts

/// Set up the VM's shared networks while the user can still type a password
/// for sudo. If that doesn't work, the VM's start says what it means.
func prepareNetworks(of vm: QEMUVM) {
    for network in vm.config.networks ?? [] where network.mode == "shared" {
        guard let subnet = network.subnet,
              HostNetworkSetup.workingBridge(forSubnet: subnet) == nil else { continue }
        printError("Setting up the network \(subnet), which takes root")
        let ensure = Process()
        ensure.executableURL = URL(fileURLWithPath: resolveExecutablePath())
        ensure.arguments = ["network", "ensure", "--subnet", subnet]
        ensure.standardOutput = FileHandle.nullDevice
        try? ensure.run()
        ensure.waitUntilExit()
    }
}
