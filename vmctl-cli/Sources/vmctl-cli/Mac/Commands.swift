import Foundation
import AppKit
import Virtualization
import ArgumentParser
import VMCtlKit

// What only macOS has: the commands for Virtualization.framework VMs, and what
// the shared commands do for them.

let platformCommands: [ParsableCommand.Type] = sharedCommands + [DockerCommand.self, ShowWindow.self]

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

/// What `vmctl start` does for a Virtualization.framework VM
struct VirtualizationStart {
    var name: String
    var iso: String?
    var gui: Bool
    var displayWidth: Int?
    var displayHeight: Int?
    /// Run the VM in this process rather than in one in the background
    var foreground: Bool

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

                guard let running = VMCtl.running(vmName) else {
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
            do { try await VMCtl().startDocker(name: vmName, progress: ProgressLine().show) } catch { failure = error }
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
                    print("  \(net.name): mac=\(net.mac)")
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

                guard let running = VMCtl.running(vmName) else {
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

/// What `vmctl stop` does for a Virtualization.framework VM
func stopVirtualizationVM(_ name: String, force: Bool, timeout: Int) throws {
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

// MARK: - status

/// What `vmctl status` does for a Virtualization.framework VM
/// - clean: remove the state that a crashed one left behind
func showVirtualizationStatus(_ name: String, clean: Bool) throws {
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

    let addresses = VMCtl.ipAddresses(of: state.networks.map { ($0.name, $0.mac) }, vmDirectory: dir)
    for net in state.networks {
        let ip = addresses[net.mac] ?? VMEntry.unknownIP
        let vmnetStatus = pidAlive(net.vmnet_pid) ? "running" : "dead"
        print("  \(net.name):")
        print("    MAC:    \(net.mac)")
        print("    IP:     \(ip)")
        print("    vmnet:  PID \(net.vmnet_pid) (\(vmnetStatus))")
    }
}

// MARK: - create

/// The options that `vmctl create` has for Virtualization.framework VMs only
struct VirtualizationCreateOptions: ParsableArguments {
    @Option(name: [.long, .customShort("e")], parsing: .upToNextOption,
            help: "Extra disk as name:size (repeatable), e.g. data:32G")
    var extraDisk: [String] = []

    @Flag(help: "Create a macOS guest and install macOS into it (Apple silicon)")
    var macos = false

    @Option(help: "Restore image (.ipsw) for --macos (default: the newest one this Mac supports, downloaded to ~/.vmctl/.ipsw)")
    var ipsw: String?

    @Flag(help: "Create a Docker host: Fedora CoreOS running dockerd, reached through <vm dir>/docker.sock (--disk is its data disk)")
    var docker = false

    @Flag(help: "With --docker: don't share your home folder into the guest (it's mounted at the same path by default)")
    var noHomeShare = false

    var isEmpty: Bool { extraDisk.isEmpty && !macos && ipsw == nil && !docker && !noHomeShare }
}

/// What `vmctl create` does for a Virtualization.framework VM
struct VirtualizationCreate {
    var name: String
    var cpus: Int
    var memory: String
    var disks: [String]
    var networks: [String]
    var cdroms: [String]
    var options: VirtualizationCreateOptions

    private var disk: String { disks.first ?? "64G" }

    func run() throws {
        guard disks.count < 2 else {
            throw ValidationError("Give --disk once, and --extra-disk for more disks")
        }
        let nets: [NetworkConfig]? = networks.isEmpty
            ? nil
            : try networks.map { try NetworkSpec.parse($0) }

        let extras: [(name: String, size: String)]? =
            options.extraDisk.isEmpty ? nil : try options.extraDisk.map {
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

        if options.docker {
            guard !options.macos, options.ipsw == nil, extras == nil, cdroms.isEmpty else {
                throw VMCtlError.configError("--docker can't be combined with --macos, --ipsw, --extra-disk or --cdrom")
            }
            let ctl = VMCtl()
            if CoreOSImage.needsDownload {
                print("A Docker host runs Fedora CoreOS, which is downloaded now (\(CoreOSImage.downloadSize)).")
            }
            try ctl.createDocker(name: name, cpus: cpus, memory: memory, disk: disk,
                                 networks: nets, shareHome: !options.noHomeShare, progress: ProgressLine().show)
            let dir = try ctl.resolveVMDir(name)
            print("Docker host '\(name)' created in \(dir.path)")
            let sock = VMCtl.dockerSocket(vmDir: dir).path
            if ctl.syncDockerAgent() {
                print("It starts when a docker command uses it:")
            } else {
                print("Start with: vmctl start \(shellQuoted(name)); then:")
            }
            print("  export DOCKER_HOST=\(shellQuoted("unix://" + sock))   (or: docker context use vmctl)")
            print("Its system, Fedora CoreOS, updates itself now and then, for the next start.")
            return
        }
        guard !options.noHomeShare else { throw VMCtlError.configError("--no-home-share needs --docker") }

        if options.macos {
            guard extras == nil else {
                throw VMCtlError.configError("--extra-disk isn't supported with --macos yet")
            }
            guard cdroms.isEmpty else {
                throw VMCtlError.configError("--cdrom isn't supported with --macos: use vmctl attach afterwards")
            }
            try createMacOS(networks: nets)
            return
        }
        guard options.ipsw == nil else { throw VMCtlError.configError("--ipsw needs --macos") }

        let drives = try parseDrives(cdroms)
        let ctl = VMCtl()
        try ctl.create(name: name, cpus: cpus, memory: memory, disk: disk,
                       networks: nets, extraDisks: extras,
                       opticalDrives: drives)
        print("VM '\(name)' created in \(VMCtl.vmctlHome.appendingPathComponent(name).path)")
        print("Start with: vmctl start \(shellQuoted(name))")
    }

    /// Runs the install on the main actor (Virtualization.framework needs the
    /// main queue) and exits when it's done.
    private func createMacOS(networks: [NetworkConfig]?) throws {
        #if arch(arm64)
        let (name, cpus, memory, disk, ipsw) = (self.name, self.cpus, self.memory, self.disk, options.ipsw)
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

/// Run a main-actor action from a command and wait for it.
func runOnMain(_ action: @escaping @MainActor () async throws -> Void) throws {
    var failure: Error?
    var done = false
    Task { @MainActor in
        do { try await action() } catch { failure = error }
        done = true
    }
    while !done { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    if let failure { throw failure }
}

// MARK: - set

/// The options that `vmctl set` has for Docker hosts only
struct DockerSetOptions: ParsableArguments {
    @Flag(inversion: .prefixedNo,
          help: "Share your home folder into the guest at the same path")
    var homeShare: Bool?

    @Option(help: "Minutes without docker use or running containers before an on-demand VM stops (0: never)")
    var idleMinutes: Int?

    var isEmpty: Bool { homeShare == nil && idleMinutes == nil }
}

/// What `vmctl set` does for a Virtualization.framework VM
/// - disk: Docker hosts: the new size of the data disk
func changeVirtualizationVM(_ name: String, cpus: Int?, memory: String?, disk: String?,
                            _ docker: DockerSetOptions) throws {
    guard cpus != nil || memory != nil || disk != nil || !docker.isEmpty else {
        throw ValidationError("Nothing to change: give --cpus, --memory, --disk, --[no-]home-share or --idle-minutes")
    }
    let ctl = VMCtl()
    let dir = try ctl.resolveVMDir(name)
    guard !ctl.isRunning(dir: dir) else {
        throw VMCtlError.configError("\(name) is running: stop it first")
    }
    let cfg = try ctl.loadConfig(dir.appendingPathComponent("vm.yaml"))
    if (disk != nil || docker.homeShare != nil || docker.idleMinutes != nil) && !cfg.vm.isDocker {
        throw VMCtlError.configError("--disk, --home-share and --idle-minutes are for Docker hosts")
    }
    let memMB = try memory.map { try VMCtl.parseSizeMiB($0) }
    if cfg.vm.isDocker {
        try ctl.updateDocker(name: name, dataSize: disk, shareHome: docker.homeShare,
                             idleMinutes: docker.idleMinutes)
    }
    if cpus != nil || memMB != nil {
        try ctl.updateConfig(name: name, cpus: cpus, memoryMB: memMB)
    }
    print("\(name) updated")
    if disk != nil { print("The guest grows its file system at the next start") }
}

// MARK: - move

/// What `vmctl move` does for a Virtualization.framework VM
/// - path: its new name, with the folder it goes into
func moveVirtualizationVM(_ name: String, to path: String) throws {
    var folders = path.components(separatedBy: "/")
    let newName = folders.removeLast()
    try runOnMain {
        let ctl = VMCtl()
        // Its own name, as a path stops being right once it has moved
        let paths = ctl.vmPaths(try ctl.resolveVMDir(name))
        let ownName = try ctl.loadConfig(paths.config).vm.name
        try ctl.move(name: ownName, toFolder: folders.joined(separator: "/"))
        try ctl.rename(name: ownName, to: newName)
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
        // From macOS 27 on, launchd also runs us when it has just loaded the
        // agent, with nobody there. It runs us again for the first connection.
        var connection = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
        guard poll(&connection, 1, 5000) > 0 else { return }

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
            guard let running = VMCtl.running(vmName) else { Darwin.exit(1) }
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

/// Shows progress in the terminal: a bar that fills, or in a file each step once
final class ProgressLine {
    private let isTerminal = isatty(STDOUT_FILENO) == 1
    private var barIsOpen = false

    func show(_ progress: DockerProgress) {
        if let fraction = progress.fraction {
            guard isTerminal else { return }
            let filled = Int(fraction * 30)
            let bar = String(repeating: "█", count: filled) + String(repeating: "░", count: 30 - filled)
            print("\r\(bar) \(progress.text)\u{1b}[K", terminator: "")
            barIsOpen = true
        } else {
            print((barIsOpen ? "\n" : "") + progress.text)
            barIsOpen = false
        }
        fflush(stdout)
    }
}

struct ShowWindow: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "show", abstract: "Open the window of a running QEMU VM, in the vmctl app")

    @Argument(help: "VM name")
    var name: String

    func run() throws {
        try AppRequest.showWindow(of: findQEMUVM(name), vmctl: URL(fileURLWithPath: resolveExecutablePath()))
    }
}
