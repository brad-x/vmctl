import Foundation
import AppKit
import Virtualization
import ArgumentParser
import VMCtlKit

@main
struct VMCtlCLI: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "vmctl",
        abstract: "VM lifecycle manager",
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

func pidAlive(_ pid: Int) -> Bool {
    kill(pid_t(pid), 0) == 0
}

// MARK: - start

struct Start: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Start a VM (runs in foreground)")

    @Argument(help: "VM name") var name: String
    @Option(help: "Attach ISO image") var iso: String?
    @Flag(help: "Enable GUI display") var gui = false
    @Option(help: "Display width in pixels (implies --gui)") var displayWidth: Int?
    @Option(help: "Display height in pixels (implies --gui)") var displayHeight: Int?

    @MainActor
    func run() async throws {
        let missing = VMCtl.resolveDependencies()
        if !missing.isEmpty {
            throw VMCtlError.configError("Missing dependencies:\n" + missing.joined(separator: "\n"))
        }

        let ctl = VMCtl()
        let enableGUI = gui || displayWidth != nil || displayHeight != nil

        print("Starting \(name)...")
        try await ctl.start(name: name, iso: iso, gui: enableGUI,
                            displayWidth: displayWidth, displayHeight: displayHeight)

        guard let running = VMCtl.runningVMs[name] else {
            throw VMCtlError.startFailed(name, "VM not found after start")
        }

        print("\(name) started (PID \(ProcessInfo.processInfo.processIdentifier))")
        for net in running.networks {
            print("  \(net.name): mac=\(net.mac)")
        }

        // Set up signal handling for graceful shutdown
        let sigintSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        let sigtermSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)

        let vmName = name
        sigintSrc.setEventHandler {
            print("\nReceived SIGINT, requesting shutdown...")
            Task { @MainActor in
                try? await ctl.stop(name: vmName)
            }
        }
        sigtermSrc.setEventHandler {
            print("\nReceived SIGTERM, requesting shutdown...")
            Task { @MainActor in
                try? await ctl.stop(name: vmName)
            }
        }
        sigintSrc.resume()
        sigtermSrc.resume()

        // If GUI, open a window
        if enableGUI {
            openVMWindow(name: name, running: running)
        }

        print("VM running. Press Ctrl-C or send SIGTERM to stop.")
        await running.waitForStop()
        print("\(name) stopped")
    }

    @MainActor
    private func openVMWindow(name: String, running: RunningVM) {
        let vmView = VZVirtualMachineView()
        vmView.virtualMachine = running.machine
        vmView.capturesSystemKeys = true
        if #available(macOS 14.0, *) {
            vmView.automaticallyReconfiguresDisplay = !running.hasStaticResolution
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 540),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false
        )
        window.title = name
        window.contentView = vmView
        window.center()
        window.makeKeyAndOrderFront(nil)

        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
}

// MARK: - stop

struct Stop: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Stop a VM")

    @Argument(help: "VM name") var name: String
    @Flag(help: "Force immediate poweroff") var force = false

    func run() throws {
        let ctl = VMCtl()
        let dir = try ctl.resolveVMDir(name)
        let paths = ctl.vmPaths(dir)

        guard let state = ctl.loadState(paths.state) else {
            throw VMCtlError.vmNotRunning(name)
        }

        let pid = state.host_pid
        guard pidAlive(pid) else {
            print("VM '\(name)' is not running (stale state, PID \(pid) dead)")
            ctl.clearState(paths.state)
            return
        }

        let sig: Int32 = force ? SIGKILL : SIGTERM
        let desc = force ? "SIGKILL" : "SIGTERM"
        print("Stopping \(name) (sending \(desc) to PID \(pid))...")
        kill(pid_t(pid), sig)

        // Wait for process to exit
        let deadline = Date().addingTimeInterval(15)
        while pidAlive(pid) && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.5)
        }

        if pidAlive(pid) {
            print("Graceful shutdown timed out, sending SIGKILL...")
            kill(pid_t(pid), SIGKILL)
            Thread.sleep(forTimeInterval: 1)
        }

        if !pidAlive(pid) {
            // Clean up state file if the process is gone
            if ctl.loadState(paths.state) != nil {
                ctl.clearState(paths.state)
            }
        }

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
        let dir = try ctl.resolveVMDir(name)
        let paths = ctl.vmPaths(dir)
        let cfg = try ctl.loadConfig(paths.config)

        guard let state = ctl.loadState(paths.state) else {
            print("Status:  stopped")
            return
        }

        guard pidAlive(state.host_pid) else {
            print("Status:  stopped")
            if clean {
                ctl.clearState(paths.state)
                print("Stale state cleared")
            }
            return
        }

        print("Status:  running")
        print("Name:    \(cfg.vm.name)")
        print("Host:    PID \(state.host_pid)")
        print("Started: \(state.started_at)")

        for net in state.networks {
            let ip = VMCtl.lookupIP(forMAC: net.mac) ?? "unknown"
            let vmnetStatus = pidAlive(net.vmnet_pid) ? "running" : "dead"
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
        let home = VMCtl.vfkitHome
        guard FileManager.default.fileExists(atPath: home.path) else {
            print("No VMs found in ~/.vfkit")
            return
        }

        let names = try FileManager.default.contentsOfDirectory(atPath: home.path)
        let dirs = names.sorted().compactMap { n -> URL? in
            let url = home.appendingPathComponent(n)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir),
                  isDir.boolValue else { return nil }
            return url
        }

        var results: [VMEntry] = []
        var seen = Set<String>()

        for dir in dirs {
            let cfgPath = dir.appendingPathComponent("vm.yaml")
            guard FileManager.default.fileExists(atPath: cfgPath.path) else { continue }
            let real = dir.resolvingSymlinksInPath().path
            guard !seen.contains(real) else { continue }
            seen.insert(real)

            guard let cfg = try? ctl.loadConfig(cfgPath) else { continue }
            let paths = ctl.vmPaths(dir)

            // Read MACs from disk
            var macs: [String: String] = [:]
            if let macFiles = try? FileManager.default.contentsOfDirectory(
                at: paths.macDir, includingPropertiesForKeys: nil
            ) {
                for f in macFiles where f.pathExtension == "mac" {
                    let stem = f.deletingPathExtension().lastPathComponent
                    let ifname = stem.contains("_")
                        ? String(stem.split(separator: "_", maxSplits: 1).last!) : stem
                    macs[ifname] = (try? String(contentsOf: f, encoding: .utf8))?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                }
            }

            // Check state file for running status
            var status = "stopped"
            var pid: Int?
            var startedAt: String?
            var ips: [String: String] = [:]

            if let state = ctl.loadState(paths.state) {
                if pidAlive(state.host_pid) {
                    status = "running"
                    pid = state.host_pid
                    startedAt = state.started_at
                    for net in state.networks {
                        if let ip = VMCtl.lookupIP(forMAC: net.mac) { ips[net.name] = ip }
                    }
                } else {
                    ctl.clearState(paths.state)
                }
            }

            let ifaces = Dictionary(uniqueKeysWithValues: macs.map { k, v in
                (k, VMEntry.InterfaceInfo(mac: v, ip: ips[k]))
            })

            results.append(VMEntry(
                name: cfg.vm.name, dir: dir.path, status: status, pid: pid,
                started_at: startedAt, cpus: cfg.vm.cpus, memory_mb: cfg.vm.memory_mb,
                interfaces: ifaces, shared_folders: cfg.shared_folders
            ))
        }

        if results.isEmpty {
            print("No VMs found in ~/.vfkit")
            return
        }

        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(results)
            print(String(data: data, encoding: .utf8)!)
            return
        }

        let hdr = row(("NAME",20), ("STATUS",10), ("PID",8), ("CPUS",6),
                       ("MEM MB",8), ("INTERFACE",10), ("MAC",20), ("IP",0))
        print(hdr)
        print(String(repeating: "─", count: hdr.count))

        for vm in results {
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
