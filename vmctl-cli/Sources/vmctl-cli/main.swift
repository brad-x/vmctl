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
        subcommands: [Start.self, Stop.self, Status.self, List.self, Create.self, SetCommand.self,
                      Attach.self, Detach.self, BootDisc.self,
                      DockerCommand.self]
    )
}

VMCtl.cliPath = resolveExecutablePath()
VMCtlCLI.main()

// MARK: - Helpers

func pad(_ s: String, _ width: Int) -> String {
    s.count >= width ? s : s + String(repeating: " ", count: width - s.count)
}

func row(_ cols: (String, Int)...) -> String {
    cols.map { pad($0.0, $0.1) }.joined()
}

/// A word to paste into a shell: as is when it's plain, else in single quotes
/// ("Debian 13" → 'Debian 13').
func shellQuoted(_ s: String) -> String {
    let plain = CharacterSet(charactersIn:
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789@%+=:,./_-")
    if !s.isEmpty, s.unicodeScalars.allSatisfy(plain.contains) { return s }
    return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

func pidAlive(_ pid: Int) -> Bool {
    kill(pid_t(pid), 0) == 0
}

func resolveExecutablePath() -> String {
    var buf = [CChar](repeating: 0, count: 4096)
    var size = UInt32(buf.count)
    if _NSGetExecutablePath(&buf, &size) == 0 {
        return FileManager.default.string(
            withFileSystemRepresentation: buf, length: strlen(buf))
    }
    return ProcessInfo.processInfo.arguments[0]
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
        abstract: "Start a VM (runs in foreground with --gui, background otherwise)")

    @Argument(help: "VM name")
    var name: String

    @Option(help: "Attach this disc image for this start only (see attach for one that stays)")
    var iso: String?

    @Flag(help: "Enable GUI display (runs in foreground)")
    var gui = false

    @Option(help: "Display width in pixels (implies --gui)")
    var displayWidth: Int?

    @Option(help: "Display height in pixels (implies --gui)")
    var displayHeight: Int?

    @Flag(help: .hidden)
    var foreground = false

    func run() throws {
        let missing = VMCtl.resolveDependencies()
        if !missing.isEmpty {
            throw VMCtlError.configError(
                "Missing dependencies:\n" + missing.joined(separator: "\n"))
        }

        let enableGUI = gui || displayWidth != nil || displayHeight != nil

        if enableGUI {
            // GUI always runs in foreground — needs NSApplication run loop
            // for VZVirtualMachineView / Metal rendering.
            let appDelegate = CLIAppDelegate(
                vmName: name, iso: iso,
                displayWidth: displayWidth, displayHeight: displayHeight)
            let app = NSApplication.shared
            app.delegate = appDelegate
            app.setActivationPolicy(.regular)
            app.run() // does not return
        } else if foreground {
            // Hidden mode: the daemon child process ends up here.
            runHeadlessForeground()
        } else if iso == nil, let dir = try? VMCtl().resolveVMDir(name),
                  let cfg = try? VMCtl().loadConfig(dir.appendingPathComponent("vm.yaml")),
                  cfg.vm.isDocker, VMCtl().syncDockerAgent(),
                  VMCtl().dockerAgentActive(name: name) {
            // A Docker host with its LaunchAgent runs in the agent's process
            try startThroughAgent(dir: dir)
        } else {
            // Default headless: spawn a background daemon and return.
            try launchDaemon()
        }
    }

    // MARK: Headless foreground (used by the daemon child)

    private func runHeadlessForeground() {
        // Ignore SIGHUP so we survive terminal closure.
        signal(SIGHUP, SIG_IGN)

        let vmName = name
        let vmISO = iso

        Task { @MainActor in
            do {
                let ctl = VMCtl()
                try await ctl.start(name: vmName, iso: vmISO, gui: false)

                guard let running = VMCtl.runningVMs[vmName] else {
                    fputs("ERROR: VM not found after start\n", stderr)
                    Darwin.exit(1)
                    return
                }

                installSignalHandlers(ctl: ctl, name: vmName)

                running.onStopped = { _ in
                    Darwin.exit(0)
                }
            } catch {
                fputs("ERROR: \(error.localizedDescription)\n", stderr)
                Darwin.exit(1)
            }
        }

        dispatchMain() // blocks forever
    }

    private func startThroughAgent(dir: URL) throws {
        let vmName = name
        var failure: Error?
        let done = DispatchSemaphore(value: 0)
        Task { @MainActor in
            do { try await VMCtl().startDocker(name: vmName) } catch { failure = error }
            done.signal()
        }
        while done.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
        if let failure { throw failure }
        let ctl = VMCtl()
        if let state = ctl.loadState(ctl.vmPaths(dir).state) {
            print("\(name) started (PID \(state.host_pid), by launchd)")
        }
        let sock = VMCtl.dockerSocket(vmDir: dir).path
        print("Docker: export DOCKER_HOST=\(shellQuoted("unix://" + sock))")
        print("  (docker commands wait while the VM boots)")
    }

    // MARK: Background daemon launcher

    private func launchDaemon() throws {
        let ctl = VMCtl()
        let dir = try ctl.resolveVMDir(name)
        let paths = ctl.vmPaths(dir)

        // Bail if already running
        if let state = ctl.loadState(paths.state), pidAlive(state.host_pid) {
            throw VMCtlError.vmAlreadyRunning(name)
        }

        // Build child arguments: re-exec ourselves with --foreground
        let execPath = resolveExecutablePath()
        var args = ["start", name, "--foreground"]
        if let iso { args += ["--iso", iso] }

        // Ensure log file exists and open for writing
        if !FileManager.default.fileExists(atPath: paths.log.path) {
            FileManager.default.createFile(atPath: paths.log.path, contents: nil)
        }
        let logFH = try FileHandle(forWritingTo: paths.log)

        logFH.seekToEndOfFile()

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: execPath)
        proc.arguments = args
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = logFH
        proc.standardError = logFH
        proc.environment = VMCtl.extendedEnv()
        try proc.run()

        print("Starting \(name) in background (PID \(proc.processIdentifier))…")

        // Poll for the state file which VMCtl.start() writes once the VM
        // configuration is built and the machine is about to launch.
        let deadline = Date().addingTimeInterval(30)
        while true {
            if let state = ctl.loadState(paths.state),
               pidAlive(state.host_pid) {
                print("\(name) started (PID \(state.host_pid))")
                for net in state.networks {
                    let ip = VMCtl.lookupIP(forMAC: net.mac)
                    print("  \(net.name): mac=\(net.mac)\(ip.map { " ip=\($0)" } ?? "")")
                }
                if let cfg = try? ctl.loadConfig(paths.config), cfg.vm.isDocker {
                    let sock = VMCtl.dockerSocket(vmDir: dir).path
                    print("Docker: export DOCKER_HOST=\(shellQuoted("unix://" + sock))")
                    print("  (docker commands wait while the VM boots)")
                }
                return // back to the shell
            }
            if !proc.isRunning {
                throw VMCtlError.startFailed(
                    name, "Process exited unexpectedly. Check log: \(paths.log.path)")
            }
            if Date() >= deadline {
                throw VMCtlError.startFailed(
                    name, "Timed out waiting for VM to start. Check log: \(paths.log.path)")
            }
            Thread.sleep(forTimeInterval: 0.5)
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
        let name = vmName
        Task { @MainActor in
            let ctl = VMCtl()
            try? await ctl.stop(name: name)
        }
        return false
    }
}

// MARK: - stop

struct Stop: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Stop a running VM via ACPI shutdown")

    @Argument(help: "VM name")
    var name: String

    @Flag(help: "Force immediate poweroff (no ACPI)")
    var force = false

    @Option(help: "Seconds to wait for ACPI shutdown before force-killing (default: 180)")
    var timeout: Int = 180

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

        let action = force ? "Forcing poweroff" : "Requesting ACPI shutdown"
        print("\(action) of \(name) (host PID \(pid))…")

        // Try the control socket first — this tells the host process to
        // perform a proper ACPI shutdown (or force-stop) and waits for
        // the VM to actually stop.  The host process stays alive.
        let clientTimeout = Double(timeout) + 15 // extra buffer for IPC
        if VMCtl.sendStopRequest(vmDir: dir, force: force, timeout: clientTimeout) {
            print("\(name) stopped")
            // Clean up state file if the host cleaned it but we still see it
            // (race window between host cleanup and our read)
            if !pidAlive(pid), ctl.loadState(paths.state) != nil {
                ctl.clearState(paths.state)
            }
            return
        }

        // Control socket unavailable (old host process, or socket error).
        // Fall back to signals.
        print("Control socket unavailable, falling back to signals…")

        if force {
            print("Sending SIGKILL to PID \(pid)…")
            kill(pid_t(pid), SIGKILL)
        } else {
            // SIGTERM gives the host a chance to do its own cleanup
            print("Sending SIGTERM to PID \(pid)…")
            kill(pid_t(pid), SIGTERM)

            let deadline = Date().addingTimeInterval(Double(timeout))
            while pidAlive(pid) && Date() < deadline {
                Thread.sleep(forTimeInterval: 1.0)
            }

            if pidAlive(pid) {
                print("Shutdown timed out after \(timeout)s, sending SIGKILL…")
                kill(pid_t(pid), SIGKILL)
            }
        }

        // Wait for the process to fully exit
        let killDeadline = Date().addingTimeInterval(10)
        while pidAlive(pid) && Date() < killDeadline {
            Thread.sleep(forTimeInterval: 0.5)
        }

        // Clean up stale state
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
        abstract: "List all VMs in ~/.vmctl (and its folders)")

    @Flag(name: .long, help: "Output as JSON")
    var json = false

    func run() throws {
        let ctl = VMCtl()
        let dirs = VMCtl.scan().vms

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
                interfaces: ifaces, shared_folders: cfg.shared_folders,
                folder: VMCtl.folder(of: dir), os: cfg.vm.os,
                cdroms: cfg.opticalDriveList, cdromBootSupported: cfg.discBootSupported))
        }

        if results.isEmpty { print("No VMs found in \(VMCtl.vmctlHome.path)"); return }

        if json {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try enc.encode(results)
            print(String(data: data, encoding: .utf8)!)
            return
        }

        // Table output. The name column fits the longest name ("Folder/Name").
        func path(_ vm: VMEntry) -> String { vm.folder.map { "\($0)/\(vm.name)" } ?? vm.name }
        let nameWidth = max(20, (results.map { path($0).count }.max() ?? 0) + 2)
        let hdr = row(("NAME",nameWidth), ("STATUS",10), ("PID",8), ("CPUS",6),
                       ("MEM MB",8), ("INTERFACE",10), ("MAC",20), ("IP",0))
        print(hdr)
        print(String(repeating: "─", count: hdr.count))

        for vm in results {
            let ifaces = vm.sortedInterfaces
            if ifaces.isEmpty {
                print(row(
                    (path(vm), nameWidth), (vm.status, 10),
                    (vm.pid.map(String.init) ?? "", 8),
                    (vm.cpus.map(String.init) ?? "", 6),
                    (vm.memory_mb.map(String.init) ?? "", 8)))
            } else {
                for (i, iface) in ifaces.enumerated() {
                    if i == 0 {
                        print(row(
                            (path(vm), nameWidth), (vm.status, 10),
                            (vm.pid.map(String.init) ?? "", 8),
                            (vm.cpus.map(String.init) ?? "", 6),
                            (vm.memory_mb.map(String.init) ?? "", 8),
                            (iface.name, 10), (iface.mac, 20),
                            (iface.ip ?? "", 0)))
                    } else {
                        print(row(
                            ("", nameWidth), ("", 10), ("", 8), ("", 6), ("", 8),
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
            help: "Network spec (repeatable)")
    var network: [String] = []

    @Option(name: [.long, .customShort("e")], parsing: .upToNextOption,
            help: "Extra disk as name:size (repeatable), e.g. data:32G")
    var extraDisk: [String] = []

    @Option(help: "Optical drive: a disc image, path=<file>,boot=on to boot from it, \"empty\" for an empty drive, or \"none\" for no drives (repeatable; default: one empty drive)")
    var cdrom: [String] = []

    @Flag(help: "Create a macOS guest and install macOS into it (Apple silicon)")
    var macos = false

    @Option(help: "Restore image (.ipsw) for --macos (default: the newest one this Mac supports, downloaded to ~/.vmctl/.ipsw)")
    var ipsw: String?

    @Flag(help: "Create a Docker host: Alpine Linux running dockerd, reached through <vm dir>/docker.sock (--disk is its data disk)")
    var docker = false

    @Flag(help: "With --docker: don't share your home folder into the guest (it's mounted at the same path by default)")
    var noHomeShare = false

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

        if docker {
            guard !macos, ipsw == nil, extras == nil, cdrom.isEmpty else {
                throw VMCtlError.configError("--docker can't be combined with --macos, --ipsw, --extra-disk or --cdrom")
            }
            let ctl = VMCtl()
            try ctl.createDocker(name: name, cpus: cpus, memory: memory, disk: disk,
                                 networks: nets, shareHome: !noHomeShare) { print($0); fflush(stdout) }
            let dir = try ctl.resolveVMDir(name)
            print("Docker host '\(name)' created in \(dir.path)")
            let sock = VMCtl.dockerSocket(vmDir: dir).path
            if ctl.syncDockerAgent() {
                print("It starts when a docker command uses it:")
            } else {
                print("Start with: vmctl start \(shellQuoted(name)); then:")
            }
            print("  export DOCKER_HOST=\(shellQuoted("unix://" + sock))   (or: docker context use vmctl)")
            return
        }
        let drives = cdrom == ["none"] ? [] : try cdrom.map { try VMCtl.parseCDROM($0) }
        guard drives.count <= VMConfig.maxOpticalDrives else {
            throw VMCtlError.disc("a VM can have \(VMConfig.maxOpticalDrives) optical drives at most")
        }
        guard drives.filter({ $0.boot == true }).count < 2 else {
            throw VMCtlError.disc("only one optical drive can be the one to boot from")
        }
        guard !noHomeShare else { throw VMCtlError.configError("--no-home-share needs --docker") }

        if macos {
            guard extras == nil else {
                throw VMCtlError.configError("--extra-disk isn't supported with --macos yet")
            }
            guard cdrom.isEmpty else {
                throw VMCtlError.configError("--cdrom isn't supported with --macos: use vmctl attach afterwards")
            }
            try createMacOS(networks: nets)
            return
        }
        guard ipsw == nil else { throw VMCtlError.configError("--ipsw needs --macos") }

        let ctl = VMCtl()
        try ctl.create(name: name, cpus: cpus, memory: memory, disk: disk,
                       networks: nets, extraDisks: extras,
                       opticalDrives: cdrom.isEmpty ? nil : drives)
        print("VM '\(name)' created in \(VMCtl.vmctlHome.appendingPathComponent(name).path)")
        print("Start with: vmctl start \(shellQuoted(name))")
    }

    /// Runs the install on the main actor (Virtualization.framework needs the
    /// main queue) and exits when it's done.
    private func createMacOS(networks: [NetworkConfig]?) throws {
        #if arch(arm64)
        let (name, cpus, memory, disk, ipsw) = (self.name, self.cpus, self.memory, self.disk, self.ipsw)
        Task { @MainActor in
            do {
                try await VMCtl().createMacOS(
                    name: name, cpus: cpus, memory: memory, disk: disk,
                    networks: networks, ipsw: ipsw) { print($0); fflush(stdout) }
                print("VM '\(name)' created in \(VMCtl.vmctlHome.appendingPathComponent(name).path)")
                print("Finish Setup Assistant with: vmctl start \(shellQuoted(name)) --gui")
                Darwin.exit(0)
            } catch {
                fputs("ERROR: \(error.localizedDescription)\n", stderr)
                Darwin.exit(1)
            }
        }
        dispatchMain()
        #else
        throw VMCtlError.configError("macOS guests need a Mac with Apple silicon")
        #endif
    }
}

// MARK: - attach, detach, boot-disc

/// Run a main-actor action from a command and wait for it.
private func runOnMain(_ action: @escaping @MainActor () async throws -> Void) throws {
    var failure: Error?
    var done = false
    Task { @MainActor in
        do { try await action() } catch { failure = error }
        done = true
    }
    while !done { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    if let failure { throw failure }
}

struct Attach: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Insert a disc into an optical drive (saved; at once if the VM runs)")

    @Argument(help: "VM name")
    var name: String

    @Option(help: "Disc image to insert")
    var cdrom: String?

    @Option(help: "Drive number, from 0 (default: the first empty drive, else 0)")
    var drive: Int?

    @Flag(name: .customLong("new"), help: "Add a drive for it (without --cdrom: an empty one)")
    var newDrive = false

    @Flag(inversion: .prefixedNo,
          help: "Boot from this disc, or not (default: leave the drive's setting)")
    var boot: Bool?

    func run() throws {
        let (name, cdrom, drive, newDrive, boot) = (self.name, self.cdrom, self.drive, self.newDrive, self.boot)
        try runOnMain {
            let n = try await VMCtl().insertDisc(name: name, path: cdrom, drive: drive,
                                                 newDrive: newDrive, boot: boot)
            let disc = cdrom.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "empty"
            print("\(name): \(disc) in optical drive \(n)")
        }
    }
}

struct Detach: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Eject a disc (saved; at once if the VM runs)")

    @Argument(help: "VM name")
    var name: String

    @Option(help: "Drive number, from 0 (default: the only drive with a disc)")
    var drive: Int?

    @Flag(help: "Remove the drive too (stopped VMs)")
    var remove = false

    func run() throws {
        let (name, drive, remove) = (self.name, self.drive, self.remove)
        try runOnMain {
            if remove {
                guard let drive else { throw ValidationError("--remove needs --drive") }
                try await VMCtl().removeDrive(name: name, drive: drive)
                print("\(name): optical drive \(drive) removed")
            } else {
                let n = try await VMCtl().ejectDisc(name: name, drive: drive)
                print("\(name): optical drive \(n) is empty")
            }
        }
    }
}

struct BootDisc: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "boot-disc",
        abstract: "Choose the optical drive to boot from (saved, used from the next start on)")

    @Argument(help: "VM name")
    var name: String

    @Option(help: "Drive number, from 0")
    var drive: Int?

    @Flag(name: .customLong("none"), help: "Boot from the disk as usual")
    var noDisc = false

    func run() throws {
        guard (drive != nil) != noDisc else { throw ValidationError("Give either --drive or --none") }
        let (name, drive) = (self.name, self.drive)
        try runOnMain {
            try await VMCtl().setBootDrive(name: name, drive: drive)
            print("\(name) boots from " + (drive.map { "the disc in optical drive \($0)" } ?? "its disk"))
        }
    }
}

// MARK: - set

struct SetCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "set",
        abstract: "Change a stopped VM's CPUs and memory, and a Docker host's data disk and home share")

    @Argument(help: "VM name")
    var name: String

    @Option(help: "Number of vCPUs")
    var cpus: Int?

    @Option(help: "Memory size, e.g. 4G, 512M")
    var memory: String?

    @Option(help: "Docker hosts: size of the /var/lib/docker disk, e.g. 128G (it can only grow)")
    var disk: String?

    @Flag(inversion: .prefixedNo,
          help: "Docker hosts: share your home folder into the guest at the same path")
    var homeShare: Bool?

    @Option(help: "Docker hosts: minutes without docker use or running containers before an on-demand VM stops (0: never)")
    var idleMinutes: Int?

    func run() throws {
        guard cpus != nil || memory != nil || disk != nil || homeShare != nil || idleMinutes != nil else {
            throw ValidationError("Nothing to change: give --cpus, --memory, --disk, --[no-]home-share or --idle-minutes")
        }
        let ctl = VMCtl()
        let dir = try ctl.resolveVMDir(name)
        guard !ctl.isRunning(dir: dir) else {
            throw VMCtlError.configError("\(name) is running: stop it first")
        }
        let cfg = try ctl.loadConfig(dir.appendingPathComponent("vm.yaml"))
        if (disk != nil || homeShare != nil || idleMinutes != nil) && !cfg.vm.isDocker {
            throw VMCtlError.configError("--disk, --home-share and --idle-minutes are for Docker hosts")
        }
        if let cpus, cpus < 1 { throw ValidationError("--cpus must be at least 1") }
        let memMB = try memory.map { try VMCtl.parseSizeMiB($0) }
        if cfg.vm.isDocker {
            try ctl.updateDocker(name: name, dataSize: disk, shareHome: homeShare,
                                 idleMinutes: idleMinutes)
        }
        if cpus != nil || memMB != nil {
            try ctl.updateConfig(name: name, cpus: cpus, memoryMB: memMB)
        }
        print("\(name) updated")
        if disk != nil { print("The guest grows its file system at the next start") }
    }
}

// MARK: - docker

struct DockerCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "docker",
        abstract: "The Docker host's on-demand start",
        subcommands: [DockerServe.self, DockerAgentSync.self])
}

/// Run by launchd when something connects to docker.sock: boots the Docker
/// host in this process, relays docker.sock and exits when the VM stops.
struct DockerServe: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "serve",
        abstract: "Run the Docker host on launchd's socket (launchd runs this)")

    @Argument(help: "Docker host name")
    var name: String

    func run() throws {
        let out = UnsafeMutablePointer<UnsafeMutablePointer<Int32>>.allocate(capacity: 1)
        defer { out.deallocate() }
        var count = 0
        let err = launch_activate_socket("Docker", out, &count)
        guard err == 0, count > 0 else {
            throw VMCtlError.configError(
                "vmctl docker serve is run by launchd (launch_activate_socket: \(String(cString: strerror(err))))")
        }
        let fds = out.pointee
        let listenFD = fds[0]
        free(fds)
        signal(SIGHUP, SIG_IGN)
        let vmName = name
        print("[vmctl] docker serve \(vmName) (PID \(getpid()))")
        fflush(stdout)

        Task { @MainActor in
            let ctl = VMCtl()
            do {
                // A launchd job only reaches folders that need permission
                // (another volume, Documents…) with Full Disk Access
                let home = VMCtl.vmctlHome.resolvingSymlinksInPath().path
                if (try? FileManager.default.contentsOfDirectory(atPath: home)) == nil, errno == EPERM {
                    throw VMCtlError.configError(
                        "macOS doesn't let vmctl into \(home) when launchd starts it. "
                        + "Give \(resolveExecutablePath()) Full Disk Access in System Settings → "
                        + "Privacy & Security, then run a docker command again")
                }
                try await ctl.start(name: vmName, dockerListenFD: listenFD)
            } catch {
                fputs("ERROR: \(error.localizedDescription)\n", stderr)
                // Turn away the waiting clients, or launchd starts us again at once
                _ = fcntl(listenFD, F_SETFL, O_NONBLOCK)
                while true {
                    let c = accept(listenFD, nil, nil)
                    if c < 0 { break }
                    close(c)
                }
                Darwin.exit(1)
            }
            guard let running = VMCtl.runningVMs[vmName] else { Darwin.exit(1) }
            installSignalHandlers(ctl: ctl, name: vmName)
            running.onStopped = { _ in Darwin.exit(0) }
            let dir = try? ctl.resolveVMDir(vmName)
            let idle = dir.flatMap { try? ctl.loadConfig($0.appendingPathComponent("vm.yaml")) }?
                .docker?.idleMinutes ?? DockerSettings.defaultIdleMinutes
            running.startDockerIdleShutdown(minutes: idle)
        }
        dispatchMain()
    }
}

/// Installs or updates the LaunchAgent for the Docker host (vmctl does this
/// itself when it creates or starts one; this is for after a move or rename).
struct DockerAgentSync: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "install",
        abstract: "Install or update the Docker host's LaunchAgent")

    func run() throws {
        let ctl = VMCtl()
        guard let host = ctl.dockerHost() else {
            ctl.syncDockerAgent()
            print("No Docker host; LaunchAgent removed if there was one")
            return
        }
        if ctl.syncDockerAgent(reload: true) {
            print("LaunchAgent \(VMCtl.dockerAgentLabel) serves \(VMCtl.dockerSocket(vmDir: host.dir).path)")
        } else {
            throw VMCtlError.configError("Couldn't install the LaunchAgent (is \(host.name) running?)")
        }
    }
}
