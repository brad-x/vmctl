import Foundation
import ArgumentParser
import VMCtlKit

@main
struct VMCtlCLI: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "vmctl",
        abstract: "vfkit VM lifecycle manager",
        subcommands: [Start.self, Stop.self, Status.self, List.self, Create.self]
    )
}

// MARK: - Helpers

func pad(_ s: String, _ width: Int) -> String {
    s.count >= width ? s : s + String(repeating: " ", count: width - s.count)
}

func row(_ cols: (String, Int)...) -> String {
    cols.map { pad($0.0, $0.1) }.joined()
}

// MARK: - start

struct Start: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Start a VM")

    @Argument(help: "VM name") var name: String
    @Option(help: "Attach ISO image") var iso: String?
    @Flag(help: "Enable GUI display") var gui = false

    func run() throws {
        let ctl = VMCtl()
        print("Starting \(name)...")
        try ctl.start(name: name, iso: iso, gui: gui)

        let state = try ctl.waitForStart(name: name)
        print("\(name) started (PID \(state.vfkit_pid))")
        for net in state.networks {
            print("  \(net.name): mac=\(net.mac)")
        }
    }
}

// MARK: - stop

struct Stop: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Stop a VM")

    @Argument(help: "VM name") var name: String

    func run() throws {
        let ctl = VMCtl()
        print("Stopping \(name)...")
        try ctl.stop(name: name)
        print("\(name) stopped")
    }
}

// MARK: - status

struct Status: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show VM status")

    @Argument(help: "VM name") var name: String
    @Flag(help: "Clear stale state") var clean = false

    func run() throws {
        let ctl = VMCtl()
        let (entry, state) = try ctl.status(name: name, clean: clean)

        guard let entry, let state else {
            print("Status:  stopped")
            if clean { print("Stale state cleared") }
            return
        }

        print("Status:  running")
        print("Name:    \(entry.name)")
        print("PID:     \(entry.pid ?? 0)")
        print("Started: \(entry.started_at ?? "unknown")")

        for net in state.networks {
            let ip = VMCtl.lookupIP(forMAC: net.mac) ?? "unknown"
            let vmnetStatus = VMCtl.pidAlive(net.vmnet_pid) ? "running" : "dead"
            print("  \(net.name):")
            print("    MAC:    \(net.mac)")
            print("    IP:     \(ip)")
            print("    vmnet:  PID \(net.vmnet_pid) (\(vmnetStatus))")
        }
    }
}

// MARK: - list

struct List: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "List all known VMs")

    @Flag(name: .long, help: "Output as JSON") var json = false

    func run() throws {
        let ctl = VMCtl()
        let vms = try ctl.list()

        if vms.isEmpty {
            print("No VMs found in ~/.vfkit")
            return
        }

        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(vms)
            print(String(data: data, encoding: .utf8)!)
            return
        }

        let hdr = row(("NAME",20), ("STATUS",10), ("PID",8), ("CPUS",6),
                       ("MEM MB",8), ("INTERFACE",10), ("MAC",20), ("IP",0))
        print(hdr)
        print(String(repeating: "─", count: hdr.count))

        for vm in vms {
            let ifaces = vm.sortedInterfaces
            if ifaces.isEmpty {
                print(row(
                    (vm.name, 20), (vm.status, 10),
                    (vm.pid.map(String.init) ?? "", 8),
                    (vm.cpus.map(String.init) ?? "", 6),
                    (vm.memory_mb.map(String.init) ?? "", 8)
                ))
            } else {
                for (i, iface) in ifaces.enumerated() {
                    if i == 0 {
                        print(row(
                            (vm.name, 20), (vm.status, 10),
                            (vm.pid.map(String.init) ?? "", 8),
                            (vm.cpus.map(String.init) ?? "", 6),
                            (vm.memory_mb.map(String.init) ?? "", 8),
                            (iface.name, 10), (iface.mac, 20), (iface.ip ?? "", 0)
                        ))
                    } else {
                        print(row(
                            ("", 20), ("", 10), ("", 8), ("", 6), ("", 8),
                            (iface.name, 10), (iface.mac, 20), (iface.ip ?? "", 0)
                        ))
                    }
                }
            }
        }
    }
}

// MARK: - create

struct Create: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Create a new VM")

    @Argument(help: "VM name") var name: String
    @Option(help: "Number of vCPUs (default: 4)") var cpus: Int = 4
    @Option(help: "Memory size e.g. 4G, 512M (default: 4G)") var memory: String = "4G"
    @Option(help: "Root disk size e.g. 64G (default: 64G)") var disk: String = "64G"
    @Option(name: .long, parsing: .upToNextOption, help: "Network spec (repeatable)")
    var network: [String] = []
    @Option(name: [.long, .customShort("e")], parsing: .upToNextOption, help: "Extra disk name:size (repeatable)")
    var extraDisk: [String] = []

    func run() throws {
        let nets: [NetworkConfig]? = network.isEmpty
            ? nil : try network.map { try NetworkSpec.parse($0) }

        let extras: [(name: String, size: String)]? = extraDisk.isEmpty ? nil : try extraDisk.map {
            guard let colon = $0.firstIndex(of: ":") else {
                throw VMCtlError.invalidSize("Extra disk format: name:size, got '\($0)'")
            }
            return (String($0[..<colon]).trimmingCharacters(in: .whitespaces),
                    String($0[$0.index(after: colon)...]).trimmingCharacters(in: .whitespaces))
        }

        let ctl = VMCtl()
        try ctl.create(name: name, cpus: cpus, memory: memory, disk: disk,
                       networks: nets, extraDisks: extras)
        print("VM '\(name)' created. Start with: vmctl start \(name)")
    }
}
