import Foundation
import AppKit
import Virtualization
import ArgumentParser
import VMCtlKit

// MARK: - Entry Point

struct VMCtlCLI: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "vmctl",
        abstract: "VM lifecycle manager backed by Virtualization.framework",
        subcommands: [Start.self, Stop.self, Status.self, List.self, Create.self]
    )
}

VMCtlCLI.main()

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

func installSignalHandlers(ctl: VMCtl, name: String) {
    let sigintSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    let sigtermSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)

    sigintSrc.setEventHandler {
        print("\nReceived SIGINT, requesting ACPI shutdown…")
        Task { @MainActor in try? await ctl.stop(name: name) }
    }
    sigtermSrc.setEventHandler {
        print("\nReceived SIGTERM, requesting ACPI shutdown…")
        Task { @MainActor in try? await ctl.stop(name: name) }
    }
    sigintSrc.resume()
    sigtermSrc.resume()
}

// MARK: - start

struct Start: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Start a VM (runs in foreground)")

    @Argument(help: "VM name")
    var name: String

    @Option(help: "Attach ISO image")
    var iso: String?

    @Flag(help: "Enable GUI display")
    var gui = false

    @Option(help: "Display width in pixels (implies --gui)")
    var displayWidth: Int?

    @Option(help: "Display height in pixels (implies --gui)")
    var displayHeight: Int?

    func run() throws {
        let missing = VMCtl.resolveDependencies()
        if !missing.isEmpty {
            throw VMCtlError.configError(
                "Missing dependencies:\n" + missing.joined(separator: "\n"))
        }

        let enableGUI = gui || displayWidth != nil || displayHeight != nil

        if enableGUI {
            // GUI mode — need a full NSApplication run loop for the VM
            // window, VZVirtualMachineView, and Metal rendering pipeline.
            let appDelegate = CLIAppDelegate(
                vmName: name, iso: iso,
                displayWidth: displayWidth, displayHeight: displayHeight)
            let app = NSApplication.shared
            app.delegate = appDelegate
            app.setActivationPolicy(.regular)
            app.run() // does not return
        } else {
            // Headless — start on the main actor, then keep alive via
            // dispatchMain() so the Virtualization run loop stays active.
            let vmName = name
            let vmISO = iso
            let semaphore = DispatchSemaphore(value: 0)
            var startError: Error?

            Task { @MainActor in
                do {
                    let ctl = VMCtl()
                    print("Starting \(vmName)…")
                    try await ctl.start(name: vmName, iso: vmISO, gui: false)

                    guard let running = VMCtl.runningVMs[vmName] else {
                        throw VMCtlError.startFailed(vmName, "VM not found after start")
                    }

                    print("\(vmName) started (PID \(ProcessInfo.processInfo.processIdentifier))")
                    for net in running.networks {
                        print("  \(net.name): mac=\(net.mac)")
                    }

                    installSignalHandlers(ctl: ctl, name: vmName)

                    running.onStopped = { _ in
                        print("\(vmName) stopped")
                        Darwin.exit(0)
                    }

                    print("VM running. Press Ctrl-C or send SIGTERM to stop.")
                } catch {
                    startError = error
                    semaphore.signal()
                }
            }

            // If the Task fails quickly the semaphore fires and we re-throw.
            if semaphore.wait(timeout: .now() + 0.5) == .success {
                throw startError!
            }

            dispatchMain() // blocks forever
        }
    }
}

// MARK: - CLI App Delegate (GUI mode)

class CLIAppDelegate: NSObject, NSApplicationDelegate {
    let vmName: String
    let iso: String?
    let displayWidth: Int?
    let displayHeight: Int?
    var window: NSWindow?

    init(vmName: String, iso: String?,
         displayWidth: Int?, displayHeight: Int?) {
        self.vmName = vmName; self.iso = iso
        self.displayWidth = displayWidth
        self.displayHeight = displayHeight
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            do {
                let ctl = VMCtl()
                print("Starting \(vmName) (GUI)…")
                try await ctl.start(
                    name: vmName, iso: iso, gui: true,
                    displayWidth: displayWidth,
                    displayHeight: displayHeight)

                guard let running = VMCtl.runningVMs[vmName] else {
                    print("ERROR: VM not found after start")
                    NSApp.terminate(nil); return
                }

                print("\(vmName) started (PID \(ProcessInfo.processInfo.processIdentifier))")
                for net in running.networks {
                    print("  \(net.name): mac=\(net.mac)")
                }

                installSignalHandlers(ctl: ctl, name: vmName)

                // Create display window
                let vmView = VZVirtualMachineView()
                vmView.virtualMachine = running.machine
                vmView.capturesSystemKeys = true
                if #available(macOS 14.0, *) {
                    vmView.automaticallyReconfiguresDisplay =
                        !running.hasStaticResolution
                }

                let w = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 960, height: 540),
                    styleMask: [.titled, .closable, .resizable, .miniaturizable],
                    backing: .buffered, defer: false)
                w.title = vmName
                w.contentView = vmView
                w.center()
                w.makeKeyAndOrderFront(nil)
                self.window = w

                NSApp.activate(ignoringOtherApps: true)

                running.onStopped = { [weak self] _ in
                    DispatchQueue.main.async {
                        print("\(self?.vmName ?? "VM") stopped")
                        NSApp.terminate(nil)
                    }
                }

                print("VM running. Close window or press Ctrl-C to stop.")
            } catch {
                print("ERROR: \(error.localizedDescription)")
                NSApp.terminate(nil)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(
        _ sender: NSApplication
    ) -> Bool {
        // Initiate graceful shutdown when the user closes the window.
        let name = vmName
        Task { @MainActor in
            let ctl = VMCtl()
            try? await ctl.stop(name: name)
        }
        return false // we'll terminate from onStopped
    }
}

// MARK: - stop

struct Stop: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Stop a running VM")

    @Argument(help: "VM name")
    var name: String

    @Flag(help: "Force immediate poweroff (SIGKILL)")
    var force = false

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
        print("Stopping \(name) (sending \(desc) to PID \(pid))…")
        kill(pid_t(pid), sig)

        // Wait up to 15 s for the host process to exit
        let deadline = Date().addingTimeInterval(15)
        while pidAlive(pid) && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.5)
        }

        if pidAlive(pid) {
            print("Graceful shutdown timed out, sending SIGKILL…")
            kill(pid_t(pid), SIGKILL)
            Thread.sleep(forTimeInterval: 1)
        }

        // Clean up stale state if the process is gone
        if !pidAlive(pid), ctl.loadState(paths.state) != nil {
            ctl.clearState(paths.state)
        }

        print("\(name) stopped")
    }
}

// MARK: - status

struct Status: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Show VM status and network info")

    @Argument(help: "VM name")
    var name: String

    @Flag(help: "Clear stale state file if VM is not running")
    var clean = false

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
    static let configuration = CommandConfiguration(
        abstract: "List all VMs in ~/.vfkit")

    @Flag(name: .long, help: "Output as JSON")
    var json = false

    func run() throws {
        let ctl = VMCtl()
        let home = VMCtl.vfkitHome
        guard FileManager.default.fileExists(atPath: home.path) else {
            print("No VMs found in ~/.vfkit"); return
        }

        let names = try FileManager.default.contentsOfDirectory(atPath: home.path)
        let dirs = names.sorted().compactMap { n -> URL? in
            let url = home.appendingPathComponent(n)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(
                atPath: url.path, isDirectory: &isDir),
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

            // MAC addresses from disk
            var macs: [String: String] = [:]
            if let macFiles = try? FileManager.default.contentsOfDirectory(
                at: paths.macDir, includingPropertiesForKeys: nil
            ) {
                for f in macFiles where f.pathExtension == "mac" {
                    let stem = f.deletingPathExtension().lastPathComponent
                    let ifname = stem.contains("_")
                        ? String(stem.split(separator: "_", maxSplits: 1).last!)
                        : stem
                    macs[ifname] = (try? String(contentsOf: f, encoding: .utf8))?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                }
            }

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
                        if let ip = VMCtl.lookupIP(forMAC: net.mac) {
                            ips[net.name] = ip
                        }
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
                interfaces: ifaces, shared_folders: cfg.shared_folders))
        }

        if results.isEmpty { print("No VMs found in ~/.vfkit"); return }

        if json {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try enc.encode(results)
            print(String(data: data, encoding: .utf8)!)
            return
        }

        // Table output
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
                    (vm.memory_mb.map(String.init) ?? "", 8)))
            } else {
                for (i, iface) in ifaces.enumerated() {
                    if i == 0 {
                        print(row(
                            (vm.name, 20), (vm.status, 10),
                            (vm.pid.map(String.init) ?? "", 8),
                            (vm.cpus.map(String.init) ?? "", 6),
                            (vm.memory_mb.map(String.init) ?? "", 8),
                            (iface.name, 10), (iface.mac, 20),
                            (iface.ip ?? "", 0)))
                    } else {
                        print(row(
                            ("", 20), ("", 10), ("", 8), ("", 6), ("", 8),
                            (iface.name, 10), (iface.mac, 20),
                            (iface.ip ?? "", 0)))
                    }
                }
            }
        }
    }
}

// MARK: - create

struct Create: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Create a new VM definition")

    @Argument(help: "VM name")
    var name: String

    @Option(help: "Number of vCPUs (default: 4)")
    var cpus: Int = 4

    @Option(help: "Memory size, e.g. 4G, 512M (default: 4G)")
    var memory: String = "4G"

    @Option(help: "Root disk size, e.g. 64G (default: 64G)")
    var disk: String = "64G"

    @Option(name: .long, parsing: .upToNextOption,
            help: "Network spec (repeatable), e.g. name=eth0,mode=shared,start=10.0.4.10,end=10.0.4.200,mask=255.255.255.0")
    var network: [String] = []

    @Option(name: [.long, .customShort("e")], parsing: .upToNextOption,
            help: "Extra disk as name:size (repeatable), e.g. data:32G")
    var extraDisk: [String] = []

    func run() throws {
        let nets: [NetworkConfig]? = network.isEmpty
            ? nil
            : try network.map { try NetworkSpec.parse($0) }

        let extras: [(name: String, size: String)]? =
            extraDisk.isEmpty ? nil : try extraDisk.map {
                guard let colon = $0.firstIndex(of: ":") else {
                    throw VMCtlError.invalidSize(
                        "Extra disk format: name:size, got '\($0)'")
                }
                return (
                    String($0[..<colon]).trimmingCharacters(in: .whitespaces),
                    String($0[$0.index(after: colon)...])
                        .trimmingCharacters(in: .whitespaces)
                )
            }

        let ctl = VMCtl()
        try ctl.create(name: name, cpus: cpus, memory: memory, disk: disk,
                       networks: nets, extraDisks: extras)
        print("VM '\(name)' created in ~/.vfkit/\(name)")
        print("Start with: vmctl start \(name)")
    }
}
