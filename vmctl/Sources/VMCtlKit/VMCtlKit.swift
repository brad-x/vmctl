import Foundation
import AppKit
import CryptoKit
import Virtualization
import Yams

// MARK: - UUID5

extension UUID {
    public static let namespaceDNS = UUID(uuidString: "6ba7b810-9dad-11d1-80b4-00c04fd430c8")!

    public static func v5(namespace: UUID, name: String) -> UUID {
        let nsBytes = withUnsafeBytes(of: namespace.uuid) { Array($0) }
        let hash = Array(Insecure.SHA1.hash(data: nsBytes + Array(name.utf8)))
        var b = Array(hash.prefix(16))
        b[6] = (b[6] & 0x0F) | 0x50
        b[8] = (b[8] & 0x3F) | 0x80
        return UUID(uuid: (b[0],b[1],b[2],b[3],b[4],b[5],b[6],b[7],
                           b[8],b[9],b[10],b[11],b[12],b[13],b[14],b[15]))
    }
}

// MARK: - Configuration Models

public struct VMConfig: Codable {
    public var vm: VMSettings
    public var networks: [NetworkConfig]
    public var extra_disks: [ExtraDiskConfig]?
    public var shared_folders: [SharedFolderConfig]?
    /// Docker hosts only (os: docker)
    public var docker: DockerSettings?
    /// Optical drives; see opticalDrives
    public var cdroms: [OpticalDriveConfig]?

    public init(vm: VMSettings, networks: [NetworkConfig], extra_disks: [ExtraDiskConfig]? = nil,
                shared_folders: [SharedFolderConfig]? = nil, docker: DockerSettings? = nil) {
        self.vm = vm; self.networks = networks; self.extra_disks = extra_disks
        self.shared_folders = shared_folders; self.docker = docker
    }
}

public struct VMSettings: Codable {
    public var name: String
    public var cpus: Int
    public var memory_mb: Int
    public var disk: String
    /// EFI variable store, or a macOS guest's auxiliary storage
    public var efi_store: String
    /// "macos" for a macOS guest; absent for Linux/EFI guests
    public var os: String?

    public init(name: String, cpus: Int, memory_mb: Int, disk: String, efi_store: String,
                os: String? = nil) {
        self.name = name; self.cpus = cpus; self.memory_mb = memory_mb
        self.disk = disk; self.efi_store = efi_store; self.os = os
    }
}

public struct NetworkConfig: Codable {
    public var name: String
    public var mode: String
    public var start_address: String?
    public var end_address: String?
    public var subnet_mask: String?
    public var interface: String?

    public init(name: String, mode: String, start_address: String? = nil,
                end_address: String? = nil, subnet_mask: String? = nil, interface: String? = nil) {
        self.name = name; self.mode = mode; self.start_address = start_address
        self.end_address = end_address; self.subnet_mask = subnet_mask; self.interface = interface
    }
}

public struct ExtraDiskConfig: Codable {
    public var name: String
    public var path: String
    public init(name: String, path: String) { self.name = name; self.path = path }
}

public struct SharedFolderConfig: Codable, Equatable {
    public var path: String
    public var tag: String
    public init(path: String, tag: String) { self.path = path; self.tag = tag }
}

// MARK: - State Models

public struct VMState: Codable {
    public var host_pid: Int
    public var vm_name: String
    public var started_at: String
    public var networks: [VMNetState]
    /// The process that runs the VM takes DISC commands on its control socket
    public var live_discs: Bool?
}

public struct VMNetState: Codable {
    public var name: String
    public var socket: String
    public var mac: String
    public var vmnet_pid: Int
}

// MARK: - List Entry

public struct VMEntry: Codable, Identifiable {
    public var id: String { name }
    public let name: String
    public let dir: String
    public let status: String
    public let pid: Int?
    public let started_at: String?
    public let cpus: Int?
    public let memory_mb: Int?
    public let interfaces: [String: InterfaceInfo]
    public let shared_folders: [SharedFolderConfig]?
    /// The folder under ~/.vmctl it's in ("Linux"), nil at the top level.
    public let folder: String?
    /// vm.yaml's os: "macos", "docker", nil for Linux/EFI guests
    public let os: String?
    public let cdroms: [OpticalDrive]
    /// Whether it can boot from a disc
    public let cdrom_boot_supported: Bool

    public var isDocker: Bool { os == "docker" }

    public struct InterfaceInfo: Codable {
        public let mac: String
        public let ip: String?

        public init(mac: String, ip: String?) {
            self.mac = mac; self.ip = ip
        }
    }

    public var isRunning: Bool { status == "running" }

    public var sortedInterfaces: [(name: String, mac: String, ip: String?)] {
        interfaces.map { ($0.key, $0.value.mac, $0.value.ip) }.sorted { $0.name < $1.name }
    }

    public var memoryFormatted: String {
        guard let mb = memory_mb else { return "—" }
        return mb >= 1024 ? "\(mb / 1024) GB" : "\(mb) MB"
    }

    public init(name: String, dir: String, status: String, pid: Int?,
                started_at: String?, cpus: Int?, memory_mb: Int?,
                interfaces: [String: InterfaceInfo], shared_folders: [SharedFolderConfig]?,
                folder: String? = nil, os: String? = nil,
                cdroms: [OpticalDrive] = [], cdromBootSupported: Bool = false) {
        self.name = name; self.dir = dir; self.status = status; self.pid = pid
        self.started_at = started_at; self.cpus = cpus; self.memory_mb = memory_mb
        self.interfaces = interfaces; self.shared_folders = shared_folders
        self.folder = folder; self.os = os
        self.cdroms = cdroms; self.cdrom_boot_supported = cdromBootSupported
    }
}

// MARK: - Running VM

/// Tracks an in-process VZVirtualMachine and its associated vmnet-helper processes.
public class RunningVM: NSObject, VZVirtualMachineDelegate {
    public let machine: VZVirtualMachine
    public let name: String
    public let startedAt: String
    public let hasDisplay: Bool
    public let hasStaticResolution: Bool
    public let networks: [NetworkInfo]
    private let statePath: URL
    private let logHandle: FileHandle?
    private let tmpDir: String

    /// Path to the per-VM control socket (vm.ctl in the VM directory).
    /// The host process listens here so external processes (CLI, GUI) can
    /// request graceful ACPI shutdown without killing the host.
    private let controlSocketPath: String

    /// File descriptor for the listening control socket.
    private var controlSocketFD: Int32 = -1

    /// GCD source that accepts incoming connections on the control socket.
    private var controlSource: DispatchSourceRead?

    public struct NetworkInfo {
        public let name: String
        public let mac: String
        public let helperProcess: Process
        public let clientSocketPath: String
    }

    /// The discs in the running VM, by drive number (-1: `start --iso`)
    var discs: [Int: any VZUSBDevice] = [:]

    /// A Docker host's docker.sock relay
    public var dockerRelay: DockerRelay?

    /// A guest that powers off when this vsock port is connected to; tried
    /// before ACPI
    public var shutdownVsockPort: UInt32?

    /// The Docker host's idle shutdown check
    var idleTimer: DispatchSourceTimer?

    public private(set) var didCleanup = false
    private var stopContinuation: CheckedContinuation<Void, Never>?
    public var onStopped: ((String) -> Void)?

    init(machine: VZVirtualMachine, name: String, startedAt: String, hasDisplay: Bool,
         hasStaticResolution: Bool, networks: [NetworkInfo], statePath: URL,
         logHandle: FileHandle?, tmpDir: String) {
        self.machine = machine; self.name = name; self.startedAt = startedAt
        self.hasDisplay = hasDisplay; self.hasStaticResolution = hasStaticResolution
        self.networks = networks
        self.statePath = statePath; self.logHandle = logHandle; self.tmpDir = tmpDir
        self.controlSocketPath = statePath.deletingLastPathComponent()
            .appendingPathComponent("vm.ctl").path
        super.init()
        machine.delegate = self
    }

    private func log(_ msg: String) {
        logHandle?.write(Data("[vmctl] \(msg)\n".utf8))
    }

    func logLine(_ msg: String) { log(msg) }

    // MARK: Control Socket

    /// Creates a Unix stream socket at `<vm_dir>/vm.ctl` and begins
    /// accepting connections.  External processes connect here and send
    /// `STOP\n` or `FORCE\n` to request shutdown, or `DISC\n` to change a
    /// disc.  The listener replies with `DONE\n` once that is done.
    public func startControlListener() {
        let path = controlSocketPath
        try? FileManager.default.removeItem(atPath: path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            log("Control socket: socket() failed: \(String(cString: strerror(errno)))")
            return
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            path.withCString { cstr in
                _ = memcpy(ptr, cstr, min(path.utf8.count, 104))
            }
        }

        guard Darwin.bind(fd, withUnsafePointer(to: &addr, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { $0 }
        }), socklen_t(MemoryLayout<sockaddr_un>.size)) == 0 else {
            close(fd)
            log("Control socket: bind() failed: \(String(cString: strerror(errno)))")
            return
        }

        guard listen(fd, 2) == 0 else {
            close(fd)
            log("Control socket: listen() failed: \(String(cString: strerror(errno)))")
            return
        }

        controlSocketFD = fd

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global())
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let clientFD = accept(fd, nil, nil)
            guard clientFD >= 0 else { return }
            self.handleControlConnection(clientFD)
        }
        source.setCancelHandler {
            close(fd)
        }
        source.resume()
        controlSource = source

        log("Control socket listening at \(path)")
    }

    /// Stops the control socket listener and removes the socket file.
    private func stopControlListener() {
        controlSource?.cancel()
        controlSource = nil
        controlSocketFD = -1
        try? FileManager.default.removeItem(atPath: controlSocketPath)
    }

    /// Handles a single client connection on the control socket.
    /// Protocol:
    ///   Client sends: `STOP\n` (ACPI) or `FORCE\n` (immediate poweroff)
    ///   Server sends: `DONE\n` once the VM has stopped
    ///                 `ERROR:<message>\n` on failure
    ///   Client sends: `DISC <drive> <path>\n` to insert a disc, without a
    ///                 path to eject it
    ///   Server sends: `DONE\n` or `ERROR:<message>\n`
    private func handleControlConnection(_ clientFD: Int32) {
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = read(clientFD, &buf, buf.count)
        guard n > 0 else { close(clientFD); return }

        let line = String(decoding: buf[0..<n], as: UTF8.self)
            .trimmingCharacters(in: .newlines)
        log("Control command received: \(line)")

        if line.hasPrefix("DISC ") {
            let parts = line.dropFirst("DISC ".count).split(separator: " ", maxSplits: 1)
            Task { @MainActor [weak self] in
                do {
                    guard let self, !self.didCleanup, let drive = parts.first.flatMap({ Int($0) }) else {
                        throw VMCtlError.disc("the VM is stopping")
                    }
                    try await self.changeDisc(drive: drive, path: parts.count > 1 ? String(parts[1]) : nil)
                    Self.socketWrite(clientFD, "DONE\n")
                } catch {
                    Self.socketWrite(clientFD, "ERROR:\(error.localizedDescription)\n")
                }
                close(clientFD)
            }
            return
        }

        let force = (line.trimmingCharacters(in: .whitespaces).uppercased() == "FORCE")

        Task { @MainActor [weak self] in
            guard let self, !self.didCleanup else {
                // Already stopped — nothing to do
                Self.socketWrite(clientFD, "DONE\n")
                close(clientFD)
                return
            }
            await self.performStop(force: force)
            Self.socketWrite(clientFD, "DONE\n")
            close(clientFD)
        }
    }

    /// Write a short string to a file descriptor (used for control socket replies).
    private static func socketWrite(_ fd: Int32, _ msg: String) {
        _ = msg.withCString { cstr in
            write(fd, cstr, strlen(cstr))
        }
    }

    // MARK: Stop

    /// Performs a graceful ACPI shutdown (or force stop) and waits until the
    /// VM has fully stopped.  Used by both the in-process stop path and the
    /// control socket handler.
    ///
    /// - Parameters:
    ///   - force: If `true`, immediately powers off the VM.
    ///   - acpiTimeout: Seconds to wait for the guest to honour the ACPI
    ///     shutdown request before falling back to a hard poweroff.
    @MainActor
    public func performStop(force: Bool = false, acpiTimeout: TimeInterval = 180) async {
        guard !didCleanup else { return }

        let state = machine.state
        guard state == .running || state == .starting else {
            cleanup()
            return
        }

        if force {
            log("Force stopping VM '\(name)'")
            try? await machine.stop()
            cleanup()
            return
        }

        if let port = shutdownVsockPort,
           let dev = machine.socketDevices.first as? VZVirtioSocketDevice {
            log("Requesting shutdown over vsock port \(port) for VM '\(name)'")
            if let conn = try? await dev.connect(toPort: port) { conn.close() }
        }

        // Request graceful ACPI shutdown
        log("Requesting ACPI shutdown for VM '\(name)' (timeout: \(Int(acpiTimeout))s)")
        try? machine.requestStop()

        // Poll until the guest shuts down or the timeout expires.
        // The VZVirtualMachineDelegate callbacks will set didCleanup
        // when the guest actually powers off.
        let deadline = Date().addingTimeInterval(acpiTimeout)
        while !didCleanup && Date() < deadline {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }

        if !didCleanup {
            log("ACPI shutdown timed out after \(Int(acpiTimeout))s, forcing stop")
            try? await machine.stop()
            cleanup()
        }
    }

    // MARK: Cleanup

    public func cleanup() {
        guard !didCleanup else { return }
        didCleanup = true

        // Tear down the control socket listener
        stopControlListener()
        dockerRelay?.stop()
        dockerRelay = nil
        idleTimer?.cancel()
        idleTimer = nil

        log("Cleaning up VM '\(name)'")
        for net in networks {
            if net.helperProcess.isRunning { net.helperProcess.terminate() }
            try? FileManager.default.removeItem(atPath: net.clientSocketPath)
            log("Terminated vmnet-helper for \(net.name)")
        }
        try? FileManager.default.removeItem(at: statePath)
        try? FileManager.default.removeItem(atPath: tmpDir)
        log("Cleanup complete for '\(name)'")

        // Resume anyone waiting on stop *before* we remove ourselves
        let cont = stopContinuation
        stopContinuation = nil
        cont?.resume()

        // Defer removal from runningVMs and callbacks to give the
        // Virtualization framework time to finish internal cleanup.
        // This prevents deallocating the VZVirtualMachine while
        // the framework still holds references into it.
        let vmName = name
        let callback = onStopped
        let logFH = logHandle
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            // Only remove if this is still the same RunningVM instance
            if let current = VMCtl.runningVMs[vmName], current === self {
                VMCtl.runningVMs.removeValue(forKey: vmName)
            }
            callback?(vmName)
            logFH?.closeFile()
        }
    }

    /// Waits until the VM has stopped (via delegate callback) or the timeout expires.
    public func waitForStop(timeout: TimeInterval = 15) async {
        if machine.state == .stopped { return }
        await withCheckedContinuation { cont in
            stopContinuation = cont
        }
    }

    // MARK: VZVirtualMachineDelegate

    public func virtualMachine(_ vm: VZVirtualMachine, didStopWithError error: Error) {
        log("VM '\(name)' stopped with error: \(error.localizedDescription)")
        cleanup()
    }

    public func guestDidStop(_ vm: VZVirtualMachine) {
        log("VM '\(name)' guest shut down")
        cleanup()
    }
}

// MARK: - Errors

public enum VMCtlError: LocalizedError {
    case vmNotFound(String)
    case vmAlreadyExists(String)
    case vmAlreadyRunning(String)
    case vmNotRunning(String)
    case startFailed(String, String)
    case invalidNetworkSpec(String)
    case invalidSize(String)
    case configError(String)
    case socketError(String)
    case socketTimeout(String)
    case disc(String)

    public var errorDescription: String? {
        switch self {
        case .vmNotFound(let n): return "VM '\(n)' not found in \(VMCtl.vmctlHome.path)"
        case .vmAlreadyExists(let n): return "VM '\(n)' already exists"
        case .vmAlreadyRunning(let n): return "VM '\(n)' is already running"
        case .vmNotRunning(let n): return "VM '\(n)' is not running"
        case .startFailed(let n, let d): return "VM '\(n)' failed to start: \(d)"
        case .invalidNetworkSpec(let s): return "Invalid network spec: \(s)"
        case .invalidSize(let s): return "Invalid size: \(s)"
        case .configError(let s): return "Config error: \(s)"
        case .socketError(let s): return "Socket error: \(s)"
        case .socketTimeout(let p): return "Timeout waiting for socket \(p)"
        case .disc(let s): return s
        }
    }
}

// MARK: - Network Spec Parsing

public struct NetworkSpec {
    public static func parse(_ spec: String) throws -> NetworkConfig {
        var parts: [String: String] = [:]
        for item in spec.split(separator: ",") {
            guard let eq = item.firstIndex(of: "=") else {
                throw VMCtlError.invalidNetworkSpec("Expected key=value in '\(item)'")
            }
            let k = String(item[item.startIndex..<eq]).trimmingCharacters(in: .whitespaces)
            let v = String(item[item.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            parts[k] = v
        }
        guard let name = parts["name"] else { throw VMCtlError.invalidNetworkSpec("Missing 'name'") }
        guard let mode = parts["mode"] else { throw VMCtlError.invalidNetworkSpec("Missing 'mode'") }

        switch mode {
        case "shared":
            guard let s = parts["start"], let e = parts["end"], let m = parts["mask"] else {
                throw VMCtlError.invalidNetworkSpec("Shared requires start, end, mask")
            }
            return NetworkConfig(name: name, mode: mode, start_address: s, end_address: e, subnet_mask: m)
        case "bridged":
            guard let iface = parts["interface"] else {
                throw VMCtlError.invalidNetworkSpec("Bridged requires 'interface'")
            }
            return NetworkConfig(name: name, mode: mode, interface: iface)
        default:
            throw VMCtlError.invalidNetworkSpec("Unknown mode: \(mode)")
        }
    }

    public static var defaultShared: NetworkConfig {
        NetworkConfig(name: "eth0", mode: "shared", start_address: "10.0.4.10",
                      end_address: "10.0.4.200", subnet_mask: "255.255.255.0")
    }
}

// MARK: - String Helpers

extension StringProtocol {
    func leftPad(toLength len: Int, with char: Character) -> String {
        let s = String(self)
        return s.count >= len ? s : String(repeating: char, count: len - s.count) + s
    }
}

// MARK: - VMCtl

public class VMCtl {
    /// Where VMs live: ~/.vmctl ($VMCTL_HOME overrides it), shared with
    /// qemuctl. A VM is a directory holding vm.yaml anywhere in the tree;
    /// directories that aren't VMs (of either kind) are folders.
    public static var vmctlHome: URL {
        let env = ProcessInfo.processInfo.environment
        if let dir = env["VMCTL_HOME"], !dir.isEmpty {
            return URL(fileURLWithPath: NSString(string: dir).expandingTildeInPath, isDirectory: true)
        }
        let home = env["HOME"] ?? "/Users/\(NSUserName())"
        return URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent(".vmctl")
    }

    /// The VM directories and folders under `vmctlHome`, in name order.
    /// Folders are paths relative to it ("Linux/Old"). The walk doesn't enter
    /// VM directories (ours or qemuctl's), hidden directories or symlinks.
    public static func scan() -> (vms: [URL], folders: [String]) {
        let fm = FileManager.default
        var vms: [URL] = []
        var folders: [String] = []
        func walk(_ dir: URL, _ rel: String) {
            guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
            for name in names.sorted() where !name.hasPrefix(".") {
                let url = dir.appendingPathComponent(name)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { continue }
                if fm.fileExists(atPath: url.appendingPathComponent("vm.yaml").path) {
                    vms.append(url)
                    continue
                }
                let isLink = (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true
                let isQEMU = fm.fileExists(atPath: url.appendingPathComponent("vm.yml").path)
                    || fm.fileExists(atPath: url.appendingPathComponent(name + ".yml").path)
                guard !isLink, !isQEMU else { continue }
                let path = rel.isEmpty ? name : rel + "/" + name
                folders.append(path)
                walk(url, path)
            }
        }
        walk(vmctlHome, "")
        return (vms, folders)
    }

    /// The folder a VM directory is in ("Linux"), nil at the top level.
    public static func folder(of dir: URL) -> String? {
        let base = vmctlHome.standardizedFileURL.pathComponents
        let parts = dir.standardizedFileURL.deletingLastPathComponent().pathComponents
        guard parts.count > base.count, Array(parts.prefix(base.count)) == base else { return nil }
        return parts.dropFirst(base.count).joined(separator: "/")
    }

    /// Resolved path to vmnet-helper
    public private(set) static var vmnetHelperBin: String?

    /// In-process running VMs, keyed by name
    public static var runningVMs: [String: RunningVM] = [:]

    /// Holds strong references to recently-stopped VMs so the Virtualization
    /// framework can finish internal cleanup (especially Metal/GPU teardown)
    /// before the VZVirtualMachine is deallocated.
    private static var recentlyStopped: [RunningVM] = []

    /// Keeps a strong reference to a stopped RunningVM indefinitely.
    /// The Virtualization framework's internal Metal/GPU pipeline cannot
    /// safely tolerate early deallocation of VZVirtualMachine.
    static func retainAfterStop(_ vm: RunningVM) {
        recentlyStopped.append(vm)
    }

    /// Returns true if a process with the given PID is alive.
    public static func pidAlive(_ pid: Int) -> Bool {
        kill(pid_t(pid), 0) == 0
    }

    /// Check for required binaries. Returns list of missing ones (empty = all good).
    public static func resolveDependencies() -> [String] {
        var missing: [String] = []
        vmnetHelperBin = findVmnetHelper()
        if vmnetHelperBin == nil {
            missing.append("vmnet-helper (MacPorts: sudo port install vmnet-helper; or https://github.com/nirs/vmnet-helper)")
        }
        return missing
    }

    /// vmnet-helper needs root (sudo) on macOS 15 and earlier; from macOS 26
    /// it runs as the user and must not be run with sudo.
    public static var vmnetHelperNeedsRoot: Bool {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion < 26
    }

    private static func findVmnetHelper() -> String? {
        // Root-owned locations first: on macOS 15 and earlier the helper
        // runs as root through sudo. MacPorts before the upstream
        // installer's /opt/vmnet-helper, which may be an older release
        // without macOS 26 support.
        let knownPaths = [
            "/opt/local/bin/vmnet-helper",
            "/opt/vmnet-helper/bin/vmnet-helper",
            "/usr/local/bin/vmnet-helper",
            "/opt/homebrew/opt/vmnet-helper/libexec/vmnet-helper",
            "/opt/homebrew/bin/vmnet-helper",
        ]
        for p in knownPaths {
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        guard let output = try? shellOutput(["/usr/local/bin/brew", "list", "vmnet-helper"]) else {
            return nil
        }
        for line in output.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasSuffix("/vmnet-helper") && !trimmed.hasSuffix("/vmnet-client") {
                if FileManager.default.isExecutableFile(atPath: trimmed) { return trimmed }
            }
        }
        return nil
    }

    public init() {}

    // MARK: Path Resolution

    public struct VMPaths {
        public let dir: URL
        public let config: URL
        public let log: URL
        public let state: URL
        public let macDir: URL
        public let vmID: String
    }

    /// A VM's directory, by its name (vm.yaml's name, in any folder) or by
    /// its path ("Linux/Debian").
    public func resolveVMDir(_ name: String) throws -> URL {
        let direct = Self.vmctlHome.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: direct.appendingPathComponent("vm.yaml").path) {
            return direct
        }
        for d in Self.scan().vms {
            if let cfg = try? loadConfig(d.appendingPathComponent("vm.yaml")),
               cfg.vm.name.lowercased() == name.lowercased() {
                return d
            }
        }
        throw VMCtlError.vmNotFound(name)
    }

    /// Refuses a name for a new VM that's taken, by a VM of either kind or a
    /// folder at the top level, or that has a slash (the folder is given
    /// separately).
    public func checkNewName(_ name: String) throws {
        guard !name.isEmpty, !name.contains("/"), !name.hasPrefix(".") else {
            throw VMCtlError.configError("'\(name)' isn't a VM name: no slashes or leading dot")
        }
        if (try? resolveVMDir(name)) != nil
            || FileManager.default.fileExists(atPath: Self.vmctlHome.appendingPathComponent(name).path) {
            throw VMCtlError.vmAlreadyExists(name)
        }
    }

    /// Move a stopped VM's directory into `folder` ("" = the top level).
    @MainActor
    public func move(name: String, toFolder folder: String) throws {
        let dir = try resolveVMDir(name)
        if let entry = try list().first(where: { $0.dir == dir.path }), entry.isRunning {
            throw VMCtlError.configError("\(name) is running: stop it before moving it")
        }
        let parent = folder.isEmpty ? Self.vmctlHome : Self.vmctlHome.appendingPathComponent(folder)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: parent.path, isDirectory: &isDir), isDir.boolValue else {
            throw VMCtlError.configError("\(folder) is not a folder")
        }
        let target = parent.appendingPathComponent(dir.lastPathComponent)
        guard target.standardizedFileURL != dir.standardizedFileURL else { return }
        guard !FileManager.default.fileExists(atPath: target.path) else {
            throw VMCtlError.configError("\(folder.isEmpty ? "" : folder + "/")\(dir.lastPathComponent) already exists")
        }
        try FileManager.default.moveItem(at: dir, to: target)
    }

    /// Rename a stopped VM: its directory (in the same folder) and the name
    /// in its vm.yaml. A change of case only ("debian" to "Debian") is fine.
    @MainActor
    public func rename(name: String, to newName: String) throws {
        let dir = try resolveVMDir(name)
        if let entry = try list().first(where: { $0.dir == dir.path }), entry.isRunning {
            throw VMCtlError.configError("\(name) is running: stop it before renaming it")
        }
        let configURL = dir.appendingPathComponent("vm.yaml")
        var cfg = try loadConfig(configURL)
        guard newName != cfg.vm.name else { return }
        if newName.lowercased() != cfg.vm.name.lowercased() {
            try checkNewName(newName)
        } else {
            guard !newName.isEmpty, !newName.contains("/"), !newName.hasPrefix(".") else {
                throw VMCtlError.configError("'\(newName)' isn't a VM name: no slashes or leading dot")
            }
        }
        let target = dir.deletingLastPathComponent().appendingPathComponent(newName)
        let fm = FileManager.default
        if target.standardizedFileURL.path.lowercased() == dir.standardizedFileURL.path.lowercased() {
            // Same name but for case: through a temporary name, as the volume
            // is usually case-insensitive
            let tmp = dir.deletingLastPathComponent().appendingPathComponent(".rename-\(UUID().uuidString)")
            try fm.moveItem(at: dir, to: tmp)
            try fm.moveItem(at: tmp, to: target)
        } else {
            guard !fm.fileExists(atPath: target.path) else {
                throw VMCtlError.vmAlreadyExists(newName)
            }
            try fm.moveItem(at: dir, to: target)
        }
        cfg.vm.name = newName
        try saveConfig(cfg, to: target.appendingPathComponent("vm.yaml"))
    }

    // Folders, for when qemuctl (which also renames its VMs) isn't installed

    public static func makeFolder(_ path: String) throws {
        let url = vmctlHome.appendingPathComponent(path)
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw VMCtlError.configError("\(path) already exists")
        }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    public static func removeFolder(_ path: String) throws {
        guard scan().folders.contains(path) else { throw VMCtlError.configError("\(path) is not a folder") }
        let url = vmctlHome.appendingPathComponent(path)
        let left = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
        guard left.allSatisfy({ $0 == ".DS_Store" }) else {
            throw VMCtlError.configError("\(path) is not empty")
        }
        try FileManager.default.removeItem(at: url)
    }

    public static func moveFolder(_ path: String, to new: String) throws {
        guard scan().folders.contains(path) else { throw VMCtlError.configError("\(path) is not a folder") }
        guard !(new + "/").hasPrefix(path + "/") else {
            throw VMCtlError.configError("cannot move \(path) into itself")
        }
        let target = vmctlHome.appendingPathComponent(new)
        guard !FileManager.default.fileExists(atPath: target.path) else {
            throw VMCtlError.configError("\(new) already exists")
        }
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: vmctlHome.appendingPathComponent(path), to: target)
    }

    public func vmPaths(_ dir: URL) -> VMPaths {
        let macDir = dir.appendingPathComponent("mac_addrs")
        try? FileManager.default.createDirectory(at: macDir, withIntermediateDirectories: true)
        let uuidFile = dir.appendingPathComponent("vm.uuid")
        let vmID: String
        if let existing = try? String(contentsOf: uuidFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines) {
            vmID = existing
        } else {
            vmID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            try? vmID.appending("\n").write(to: uuidFile, atomically: true, encoding: .utf8)
        }
        return VMPaths(
            dir: dir, config: dir.appendingPathComponent("vm.yaml"),
            log: dir.appendingPathComponent("vm.log"), state: dir.appendingPathComponent("vm.state"),
            macDir: macDir, vmID: vmID
        )
    }

    // MARK: Config I/O

    public func loadConfig(_ path: URL) throws -> VMConfig {
        let text = try String(contentsOf: path, encoding: .utf8)
        return try YAMLDecoder().decode(VMConfig.self, from: text)
    }

    public func saveConfig(_ config: VMConfig, to path: URL) throws {
        let text = try YAMLEncoder().encode(config)
        try text.write(to: path, atomically: true, encoding: .utf8)
    }

    // MARK: MAC Handling

    public func macForInterface(vmID: String, ifname: String, macDir: URL) -> String {
        let macFile = macDir.appendingPathComponent("\(vmID)_\(ifname).mac")
        if let existing = try? String(contentsOf: macFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines) {
            return existing
        }
        let u = UUID.v5(namespace: .namespaceDNS, name: "\(vmID):\(ifname)")
        let hex = u.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let raw = String(hex.prefix(10))
        let mac = "02:" + stride(from: 0, to: 10, by: 2).map { i in
            let s = raw.index(raw.startIndex, offsetBy: i)
            let e = raw.index(s, offsetBy: 2)
            return String(raw[s..<e])
        }.joined(separator: ":")
        try? mac.appending("\n").write(to: macFile, atomically: true, encoding: .utf8)
        return mac
    }

    // MARK: IP Lookup

    public static func lookupIP(forMAC mac: String) -> String? {
        let norm = normalizeMAC(mac)
        if let ip = parseDHCPDLeases(targetMAC: norm) { return ip }
        return parseARPTable(strippedMAC: stripLeadingZerosMAC(mac))
    }

    public static func normalizeMAC(_ mac: String) -> String {
        mac.split(separator: ":").map {
            $0.lowercased().leftPad(toLength: 2, with: "0")
        }.joined(separator: ":")
    }

    public static func stripLeadingZerosMAC(_ mac: String) -> String {
        mac.split(separator: ":").map {
            let s = $0.lowercased().drop(while: { $0 == "0" })
            return s.isEmpty ? "0" : String(s)
        }.joined(separator: ":")
    }

    private static func parseDHCPDLeases(targetMAC: String) -> String? {
        guard let text = try? String(contentsOfFile: "/var/db/dhcpd_leases", encoding: .utf8)
        else { return nil }
        var ip: String?
        for line in text.components(separatedBy: .newlines) {
            let l = line.trimmingCharacters(in: .whitespaces)
            if l.hasPrefix("ip_address=") {
                ip = String(l.dropFirst(11))
            } else if l.hasPrefix("hw_address=") {
                var hw = String(l.dropFirst(11))
                if let comma = hw.firstIndex(of: ",") { hw = String(hw[hw.index(after: comma)...]) }
                if normalizeMAC(hw) == targetMAC, let ip { return ip }
            } else if l == "}" {
                ip = nil
            }
        }
        return nil
    }

    private static func parseARPTable(strippedMAC: String) -> String? {
        guard let out = try? shellOutput(["/usr/sbin/arp", "-a"]) else { return nil }
        for line in out.components(separatedBy: .newlines) {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            if parts.count >= 4, parts[3].lowercased() == strippedMAC {
                return parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "()"))
            }
        }
        return nil
    }

    // MARK: State Management

    public func loadState(_ stateFile: URL) -> VMState? {
        guard let data = try? Data(contentsOf: stateFile),
              let state = try? JSONDecoder().decode(VMState.self, from: data) else { return nil }
        return state
    }

    public func saveState(_ stateFile: URL, hostPID: Int, vmName: String,
                          networks: [(name: String, socket: String, mac: String, pid: Int)]) {
        let state = VMState(
            host_pid: hostPID, vm_name: vmName,
            started_at: ISO8601DateFormatter().string(from: Date()),
            networks: networks.map { VMNetState(name: $0.name, socket: $0.socket, mac: $0.mac, vmnet_pid: $0.pid) },
            live_discs: true
        )
        if let data = try? JSONEncoder().encode(state) {
            var json = String(data: data, encoding: .utf8) ?? "{}"
            json += "\n"
            try? json.write(to: stateFile, atomically: true, encoding: .utf8)
        }
    }

    public func clearState(_ stateFile: URL) {
        try? FileManager.default.removeItem(at: stateFile)
    }

    // MARK: Size Parsing

    public static func parseSizeMiB(_ s: String) throws -> Int {
        let t = s.trimmingCharacters(in: .whitespaces)
        let units: [Character: Int] = ["M": 1, "G": 1024, "T": 1024 * 1024]
        if let last = t.last?.uppercased().first, let mult = units[last] {
            guard let val = Double(t.dropLast()) else { throw VMCtlError.invalidSize(s) }
            return Int(val * Double(mult))
        }
        guard let val = Int(t) else { throw VMCtlError.invalidSize(s) }
        return val
    }

    public static func parseSizeBytes(_ s: String) throws -> Int {
        try parseSizeMiB(s) * 1024 * 1024
    }

    // MARK: Environment

    public static func extendedEnv() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        if let helper = vmnetHelperBin {
            let dir = URL(fileURLWithPath: helper).deletingLastPathComponent().path
            env["PATH"] = dir + ":" + (env["PATH"] ?? "/usr/bin:/bin")
        }
        return env
    }

    // MARK: Shell Helpers

    public static func shellOutput(_ args: [String]) throws -> String {
        let proc = Process()
        let pipe = Pipe()
        proc.executableURL = URL(fileURLWithPath: args[0])
        proc.arguments = Array(args.dropFirst())
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        proc.environment = extendedEnv()
        try proc.run()
        proc.waitUntilExit()
        return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    }

    // MARK: - Socket Helpers

    private func waitForSocket(_ path: String, timeout: TimeInterval = 10) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !FileManager.default.fileExists(atPath: path) {
            if Date() >= deadline { throw VMCtlError.socketTimeout(path) }
            Thread.sleep(forTimeInterval: 0.5)
        }
    }

    /// Creates a SOCK_DGRAM unix socket, binds it to a client path, and connects to the
    /// vmnet-helper socket. Returns the FileHandle for use with VZFileHandleNetworkDeviceAttachment.
    private func connectToVmnetHelper(helperSocketPath: String, clientSocketPath: String) throws -> FileHandle {
        try? FileManager.default.removeItem(atPath: clientSocketPath)

        let sock = socket(AF_UNIX, SOCK_DGRAM, 0)
        guard sock >= 0 else {
            throw VMCtlError.socketError("socket() failed: \(String(cString: strerror(errno)))")
        }

        // Buffer sizes for performance
        var sndbuf: Int32 = 1 * 1024 * 1024
        var rcvbuf: Int32 = 4 * 1024 * 1024
        setsockopt(sock, SOL_SOCKET, SO_SNDBUF, &sndbuf, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(sock, SOL_SOCKET, SO_RCVBUF, &rcvbuf, socklen_t(MemoryLayout<Int32>.size))

        // Bind our client socket
        var clientAddr = sockaddr_un()
        clientAddr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &clientAddr.sun_path) { ptr in
            clientSocketPath.withCString { cstr in
                _ = memcpy(ptr, cstr, min(clientSocketPath.utf8.count, 104))
            }
        }
        guard Darwin.bind(sock, withUnsafePointer(to: &clientAddr, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { $0 }
        }), socklen_t(MemoryLayout<sockaddr_un>.size)) == 0 else {
            close(sock)
            throw VMCtlError.socketError("bind() failed for \(clientSocketPath): \(String(cString: strerror(errno)))")
        }

        // Connect to the helper's socket
        var serverAddr = sockaddr_un()
        serverAddr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &serverAddr.sun_path) { ptr in
            helperSocketPath.withCString { cstr in
                _ = memcpy(ptr, cstr, min(helperSocketPath.utf8.count, 104))
            }
        }
        guard Darwin.connect(sock, withUnsafePointer(to: &serverAddr, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { $0 }
        }), socklen_t(MemoryLayout<sockaddr_un>.size)) == 0 else {
            close(sock)
            throw VMCtlError.socketError("connect() failed to \(helperSocketPath): \(String(cString: strerror(errno)))")
        }

        return FileHandle(fileDescriptor: sock, closeOnDealloc: true)
    }

    // MARK: - Control Socket Client

    /// Connects to a running VM's control socket at `<vmDir>/vm.ctl`,
    /// sends `STOP` or `FORCE`, and blocks until the host replies with
    /// `DONE` or the timeout expires.
    ///
    /// Used by the CLI `stop` command and by the GUI when stopping a VM
    /// that was started by an external process.
    ///
    /// - Returns: `true` if the VM confirmed it has stopped.
    public static func sendStopRequest(vmDir: URL, force: Bool = false,
                                       timeout: TimeInterval = 195) -> Bool {
        controlRequest(vmDir: vmDir, force ? "FORCE\n" : "STOP\n", timeout: timeout) == "DONE"
    }

    /// Send a command to the control socket and wait for its reply; nil
    /// without one.
    static func controlRequest(vmDir: URL, _ command: String, timeout: TimeInterval) -> String? {
        let ctlPath = vmDir.appendingPathComponent("vm.ctl").path
        guard FileManager.default.fileExists(atPath: ctlPath) else { return nil }

        let sock = socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else { return nil }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ctlPath.withCString { cstr in
                _ = memcpy(ptr, cstr, min(ctlPath.utf8.count, 104))
            }
        }
        guard Darwin.connect(sock, withUnsafePointer(to: &addr, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { $0 }
        }), socklen_t(MemoryLayout<sockaddr_un>.size)) == 0 else {
            close(sock)
            return nil
        }

        // Send command
        _ = command.withCString { write(sock, $0, strlen($0)) }

        // Wait for the host to reply with DONE (or ERROR)
        var pfd = pollfd(fd: sock, events: Int16(POLLIN), revents: 0)
        let timeoutMs = Int32(clamping: Int64(timeout * 1000))

        let result = poll(&pfd, 1, timeoutMs)
        defer { close(sock) }

        guard result > 0 else { return nil }

        var buf = [UInt8](repeating: 0, count: 4096)
        let n = read(sock, &buf, buf.count)
        guard n > 0 else { return nil }

        return String(decoding: buf[0..<n], as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Fire-and-forget variant: sends the stop command but does not wait
    /// for the VM to finish shutting down.  Returns `true` if the command
    /// was delivered to the control socket.
    ///
    /// Used by the GUI to request shutdown of an externally-started VM
    /// without blocking the UI.
    public static func sendStopCommand(vmDir: URL, force: Bool = false) -> Bool {
        let ctlPath = vmDir.appendingPathComponent("vm.ctl").path
        guard FileManager.default.fileExists(atPath: ctlPath) else { return false }

        let sock = socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else { return false }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ctlPath.withCString { cstr in
                _ = memcpy(ptr, cstr, min(ctlPath.utf8.count, 104))
            }
        }
        guard Darwin.connect(sock, withUnsafePointer(to: &addr, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { $0 }
        }), socklen_t(MemoryLayout<sockaddr_un>.size)) == 0 else {
            close(sock)
            return false
        }

        let cmd = force ? "FORCE\n" : "STOP\n"
        _ = cmd.withCString { write(sock, $0, strlen($0)) }
        close(sock)
        return true
    }

    // MARK: - VZ Configuration Builder

    private func buildVZConfiguration(
        vmCfg: VMSettings, diskURL: URL, efiURL: URL,
        networkAttachments: [(fileHandle: FileHandle, mac: String)],
        sharedFolders: [SharedFolderConfig],
        extraDisks: [ExtraDiskConfig], vmDir: URL,
        discs: DiscSet, bootFromDisc: Bool,
        gui: Bool, displayWidth: Int?, displayHeight: Int?,
        logFH: FileHandle
    ) throws -> VZVirtualMachineConfiguration {
        let config = VZVirtualMachineConfiguration()
        config.cpuCount = vmCfg.cpus
        config.memorySize = UInt64(vmCfg.memory_mb) * 1024 * 1024

        // EFI bootloader
        let bootLoader = VZEFIBootLoader()
        if FileManager.default.fileExists(atPath: efiURL.path) {
            bootLoader.variableStore = VZEFIVariableStore(url: efiURL)
        } else {
            bootLoader.variableStore = try VZEFIVariableStore(creatingVariableStoreAt: efiURL)
        }
        do {
            try EFIBootOrder.update(efiURL, discFirst: bootFromDisc)
        } catch where !bootFromDisc {
            // Nothing asked for: the VM boots as its firmware has it
        }
        config.bootLoader = bootLoader
        config.platform = VZGenericPlatformConfiguration()

        // Entropy
        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]

        // Storage
        var storage: [VZStorageDeviceConfiguration] = []
        let rootAttachment = try VZDiskImageStorageDeviceAttachment(url: diskURL, readOnly: false)
        storage.append(VZVirtioBlockDeviceConfiguration(attachment: rootAttachment))

        for d in extraDisks {
            var dpath = URL(fileURLWithPath: d.path)
            if !d.path.hasPrefix("/") { dpath = vmDir.appendingPathComponent(d.path) }
            let att = try VZDiskImageStorageDeviceAttachment(url: dpath, readOnly: false)
            storage.append(VZVirtioBlockDeviceConfiguration(attachment: att))
        }
        config.storageDevices = storage
        config.usbControllers = [discs.controller]

        // Network (vmnet-helper via unix datagram sockets)
        config.networkDevices = networkAttachments.map { net in
            let dev = VZVirtioNetworkDeviceConfiguration()
            dev.attachment = VZFileHandleNetworkDeviceAttachment(fileHandle: net.fileHandle)
            if let mac = VZMACAddress(string: net.mac) { dev.macAddress = mac }
            return dev
        }

        // Shared folders (VirtioFS)
        config.directorySharingDevices = sharedFolders.map { sf in
            let dir = VZSharedDirectory(url: URL(fileURLWithPath: sf.path), readOnly: false)
            let share = VZSingleDirectoryShare(directory: dir)
            let dev = VZVirtioFileSystemDeviceConfiguration(tag: sf.tag)
            dev.share = share
            return dev
        }

        // Vsock
        config.socketDevices = [VZVirtioSocketDeviceConfiguration()]

        // Audio
        let audioIn = VZVirtioSoundDeviceConfiguration()
        let inputStream = VZVirtioSoundDeviceInputStreamConfiguration()
        inputStream.source = VZHostAudioInputStreamSource()
        audioIn.streams = [inputStream]
        let audioOut = VZVirtioSoundDeviceConfiguration()
        let outputStream = VZVirtioSoundDeviceOutputStreamConfiguration()
        outputStream.sink = VZHostAudioOutputStreamSink()
        audioOut.streams = [outputStream]
        config.audioDevices = [audioIn, audioOut]

        // Serial console — output to log file
        let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
        let serialInput = Pipe()
        serial.attachment = VZFileHandleSerialPortAttachment(
            fileHandleForReading: serialInput.fileHandleForReading,
            fileHandleForWriting: logFH)
        config.serialPorts = [serial]

        // GUI: graphics + input devices
        if gui {
            let graphics = VZVirtioGraphicsDeviceConfiguration()
            let pixelWidth: Int
            let pixelHeight: Int
            if let w = displayWidth, let h = displayHeight {
                // Exact pixel resolution, no scaling
                pixelWidth = w
                pixelHeight = h
            } else {
                // Default 1280x800 in points, scaled to Retina
                let scaleFactor = NSScreen.main?.backingScaleFactor ?? 2.0
                pixelWidth = Int(1280.0 * scaleFactor)
                pixelHeight = Int(800.0 * scaleFactor)
            }
            graphics.scanouts = [VZVirtioGraphicsScanoutConfiguration(
                widthInPixels: pixelWidth, heightInPixels: pixelHeight)]
            config.graphicsDevices = [graphics]
            config.keyboards = [VZUSBKeyboardConfiguration()]
            config.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()]
        }

        try config.validate()
        return config
    }

    // MARK: - Commands

    // MARK: list

    @MainActor
    public func list() throws -> [VMEntry] {
        let dirs = Self.scan().vms

        var results: [VMEntry] = []
        var seen = Set<String>()

        for dir in dirs {
            let cfgPath = dir.appendingPathComponent("vm.yaml")
            guard FileManager.default.fileExists(atPath: cfgPath.path) else { continue }
            let real = dir.resolvingSymlinksInPath().path
            guard !seen.contains(real) else { continue }
            seen.insert(real)

            guard let cfg = try? loadConfig(cfgPath) else { continue }
            let paths = vmPaths(dir)

            // MAC addresses from disk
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

            var status = "stopped"
            var pid: Int?
            var startedAt: String?
            var ips: [String: String] = [:]

            // Check in-memory running VMs first (primary source of truth
            // when this process owns the VM).
            if let running = Self.runningVMs[cfg.vm.name],
               !running.didCleanup,
               running.machine.state == .running || running.machine.state == .starting {
                status = "running"
                pid = Int(ProcessInfo.processInfo.processIdentifier)
                startedAt = running.startedAt
                for net in running.networks {
                    if let ip = Self.lookupIP(forMAC: net.mac) { ips[net.name] = ip }
                }
            } else if let state = loadState(paths.state) {
                // State file exists but no in-memory VM — check if the
                // host process (e.g. a CLI-launched daemon) is still alive.
                if Self.pidAlive(state.host_pid) {
                    status = "running"
                    pid = state.host_pid
                    startedAt = state.started_at
                    for net in state.networks {
                        if let ip = Self.lookupIP(forMAC: net.mac) { ips[net.name] = ip }
                    }
                } else {
                    // Process is dead — clean up stale state
                    clearState(paths.state)
                }
            }

            let ifaces = Dictionary(uniqueKeysWithValues: macs.map { k, v in
                (k, VMEntry.InterfaceInfo(mac: v, ip: ips[k]))
            })

            results.append(VMEntry(
                name: cfg.vm.name, dir: dir.path, status: status, pid: pid,
                started_at: startedAt, cpus: cfg.vm.cpus, memory_mb: cfg.vm.memory_mb,
                interfaces: ifaces, shared_folders: cfg.shared_folders,
                folder: Self.folder(of: dir), os: cfg.vm.os,
                cdroms: cfg.opticalDriveList, cdromBootSupported: cfg.discBootSupported
            ))
        }
        return results
    }

    // MARK: status

    @MainActor
    public func status(name: String) throws -> (entry: VMEntry?, running: RunningVM?) {
        let dir = try resolveVMDir(name)
        let paths = vmPaths(dir)
        let cfg = try loadConfig(paths.config)

        guard let running = Self.runningVMs[cfg.vm.name],
              !running.didCleanup,
              running.machine.state == .running else {
            return (nil, nil)
        }

        var ips: [String: String] = [:]
        var macs: [String: String] = [:]
        for net in running.networks {
            macs[net.name] = net.mac
            if let ip = Self.lookupIP(forMAC: net.mac) { ips[net.name] = ip }
        }
        let ifaces = Dictionary(uniqueKeysWithValues: macs.map { k, v in
            (k, VMEntry.InterfaceInfo(mac: v, ip: ips[k]))
        })

        let entry = VMEntry(
            name: cfg.vm.name, dir: dir.path, status: "running",
            pid: Int(ProcessInfo.processInfo.processIdentifier),
            started_at: running.startedAt, cpus: cfg.vm.cpus, memory_mb: cfg.vm.memory_mb,
            interfaces: ifaces, shared_folders: cfg.shared_folders
        )
        return (entry, running)
    }

    // MARK: updateConfig

    public func updateConfig(name: String, cpus: Int? = nil, memoryMB: Int? = nil,
                              sharedFolders: [SharedFolderConfig]? = nil,
                              networks: [NetworkConfig]? = nil) throws {
        let dir = try resolveVMDir(name)
        let cfgPath = dir.appendingPathComponent("vm.yaml")
        var cfg = try loadConfig(cfgPath)
        if let cpus { cfg.vm.cpus = cpus }
        if let memoryMB { cfg.vm.memory_mb = memoryMB }
        if let sharedFolders { cfg.shared_folders = sharedFolders.isEmpty ? nil : sharedFolders }
        if let networks { cfg.networks = networks }
        try saveConfig(cfg, to: cfgPath)
    }

    // MARK: start

    @MainActor
    public func start(name: String, iso: String? = nil, gui: Bool = false,
                      displayWidth: Int? = nil, displayHeight: Int? = nil,
                      dockerListenFD: Int32? = nil) async throws {
        let missing = Self.resolveDependencies()
        if !missing.isEmpty {
            throw VMCtlError.configError("Missing dependencies:\n" + missing.joined(separator: "\n"))
        }
        guard let helperBin = Self.vmnetHelperBin else {
            throw VMCtlError.configError("vmnet-helper not found. Install via: brew install vmnet-helper")
        }

        let dir = try resolveVMDir(name)
        let paths = vmPaths(dir)

        // Check not already running (in-memory)
        if let running = Self.runningVMs[name], !running.didCleanup,
           running.machine.state == .running || running.machine.state == .starting {
            throw VMCtlError.vmAlreadyRunning(name)
        }

        // Check not already running (external process via state file)
        if let state = loadState(paths.state), Self.pidAlive(state.host_pid) {
            throw VMCtlError.vmAlreadyRunning(name)
        }

        clearState(paths.state)
        Self.runningVMs.removeValue(forKey: name)

        let cfg = try loadConfig(paths.config)
        let vmCfg = cfg.vm

        // Resolve disk paths
        var diskURL = URL(fileURLWithPath: vmCfg.disk)
        if !vmCfg.disk.hasPrefix("/") { diskURL = dir.appendingPathComponent(vmCfg.disk) }
        var efiURL = URL(fileURLWithPath: vmCfg.efi_store)
        if !vmCfg.efi_store.hasPrefix("/") { efiURL = dir.appendingPathComponent(vmCfg.efi_store) }

        // Open log file
        if !FileManager.default.fileExists(atPath: paths.log.path) {
            FileManager.default.createFile(atPath: paths.log.path, contents: nil)
        }
        guard let logFH = FileHandle(forWritingAtPath: paths.log.path) else {
            throw VMCtlError.configError("Cannot open log file \(paths.log.path)")
        }
        logFH.seekToEndOfFile()

        func log(_ msg: String) {
            logFH.write(Data("[vmctl] \(msg)\n".utf8))
        }

        // Temp directory for client sockets
        let tmpDir = NSTemporaryDirectory() + "vmctl-\(vmCfg.name)-\(ProcessInfo.processInfo.processIdentifier)"
        try FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)

        // Launch vmnet-helpers and connect sockets
        let env = Self.extendedEnv()
        var networkInfos: [(name: String, fileHandle: FileHandle, mac: String, process: Process, clientPath: String)] = []

        for net in cfg.networks {
            let helperSocket = tmpDir + "/vmnet-\(net.name).sock"
            log("[\(net.name)] \(net.mode) -> \(helperSocket)")

            var args: [String]
            switch net.mode {
            case "shared":
                args = [helperBin, "--socket", helperSocket,
                        "--operation-mode", "shared",
                        "--start-address", net.start_address ?? "",
                        "--end-address", net.end_address ?? "",
                        "--subnet-mask", net.subnet_mask ?? ""]
            case "bridged":
                args = [helperBin, "--socket", helperSocket,
                        "--operation-mode", "bridged",
                        "--shared-interface", net.interface ?? ""]
            default:
                throw VMCtlError.configError("Invalid network mode: \(net.mode)")
            }

            let proc = Process()
            if Self.vmnetHelperNeedsRoot {
                // -n: fail rather than wait for a password nobody can type
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
                proc.arguments = ["-n"] + args
            } else {
                proc.executableURL = URL(fileURLWithPath: helperBin)
                proc.arguments = Array(args.dropFirst())
            }
            proc.standardOutput = logFH
            proc.standardError = logFH
            proc.environment = env
            try proc.run()

            try waitForSocket(helperSocket)

            // Connect a SOCK_DGRAM socket to the helper
            let clientPath = tmpDir + "/\(net.name)-client.sock"
            let fh = try connectToVmnetHelper(helperSocketPath: helperSocket, clientSocketPath: clientPath)

            let mac = macForInterface(vmID: paths.vmID, ifname: net.name, macDir: paths.macDir)
            log("[\(net.name)] mac=\(mac)")
            networkInfos.append((net.name, fh, mac, proc, clientPath))
        }

        // Build Virtualization.framework configuration
        let vzConfig: VZVirtualMachineConfiguration
        var discs = DiscSet()
        if !vmCfg.isDocker {
            do {
                discs = try DiscSet(cfg, iso: iso, log: log)
            } catch {
                for net in networkInfos where net.process.isRunning { net.process.terminate() }
                try? FileManager.default.removeItem(atPath: tmpDir)
                throw error
            }
        }
        if vmCfg.isDocker {
            do {
                guard let docker = cfg.docker else {
                    throw VMCtlError.configError("\(paths.config.path) has no docker: section")
                }
                guard iso == nil, !gui else {
                    throw VMCtlError.configError("Docker hosts have no display and boot no ISO")
                }
                vzConfig = try buildDockerConfiguration(
                    vmCfg: vmCfg, docker: docker, vmDir: dir, diskURL: diskURL,
                    networkAttachments: networkInfos.map { ($0.fileHandle, $0.mac) },
                    sharedFolders: cfg.shared_folders ?? [],
                    workDir: URL(fileURLWithPath: tmpDir), logFH: logFH)
            } catch {
                for net in networkInfos where net.process.isRunning { net.process.terminate() }
                try? FileManager.default.removeItem(atPath: tmpDir)
                throw error
            }
        } else if vmCfg.isMacOS {
            #if arch(arm64)
            vzConfig = try buildMacConfiguration(
                vmCfg: vmCfg, vmDir: dir, diskURL: diskURL,
                networkAttachments: networkInfos.map { ($0.fileHandle, $0.mac) },
                sharedFolders: cfg.shared_folders ?? [],
                extraDisks: cfg.extra_disks ?? [],
                discs: discs, displayWidth: displayWidth, displayHeight: displayHeight)
            #else
            for net in networkInfos where net.process.isRunning { net.process.terminate() }
            throw VMCtlError.configError("macOS guests need a Mac with Apple silicon")
            #endif
        } else {
            vzConfig = try buildVZConfiguration(
                vmCfg: vmCfg, diskURL: diskURL, efiURL: efiURL,
                networkAttachments: networkInfos.map { ($0.fileHandle, $0.mac) },
                sharedFolders: cfg.shared_folders ?? [],
                extraDisks: cfg.extra_disks ?? [], vmDir: dir,
                discs: discs, bootFromDisc: cfg.bootDrive != nil,
                gui: gui, displayWidth: displayWidth, displayHeight: displayHeight,
                logFH: logFH
            )
        }

        log("Creating VZVirtualMachine: cpus=\(vmCfg.cpus), memory=\(vmCfg.memory_mb)MB, gui=\(gui)")

        // Create the VM
        let machine = VZVirtualMachine(configuration: vzConfig)

        let running = RunningVM(
            machine: machine, name: vmCfg.name,
            startedAt: ISO8601DateFormatter().string(from: Date()),
            hasDisplay: gui || vmCfg.isMacOS,
            hasStaticResolution: displayWidth != nil && displayHeight != nil,
            networks: networkInfos.map {
                RunningVM.NetworkInfo(name: $0.name, mac: $0.mac,
                                     helperProcess: $0.process, clientSocketPath: $0.clientPath)
            },
            statePath: paths.state, logHandle: logFH, tmpDir: tmpDir
        )
        Self.runningVMs[vmCfg.name] = running
        running.adoptDiscs(discs)

        // A Docker host's socket exists before `vmctl start` returns, so
        // docker commands run right after it wait for dockerd
        if vmCfg.isDocker {
            let relay = DockerRelay(
                socketPath: Self.dockerSocket(vmDir: dir).path, machine: machine,
                port: Self.dockerVsockPort, listenFD: dockerListenFD, log: log)
            do {
                try relay.start()
                running.dockerRelay = relay
            } catch {
                log("Docker socket: \(error.localizedDescription)")
            }
            running.shutdownVsockPort = Self.shutdownVsockPort
        }

        // Write state file (for display info and stale-state detection on relaunch)
        saveState(paths.state, hostPID: Int(ProcessInfo.processInfo.processIdentifier),
                  vmName: vmCfg.name,
                  networks: networkInfos.map { ($0.name, "", $0.mac, Int($0.process.processIdentifier)) })

        // Start the VM
        do {
            try await machine.start()
            log("VM '\(vmCfg.name)' started successfully")
            // Begin accepting stop commands on the control socket
            running.startControlListener()
        } catch {
            log("VM '\(vmCfg.name)' failed to start: \(error.localizedDescription)")
            running.cleanup()
            throw VMCtlError.startFailed(vmCfg.name, error.localizedDescription)
        }
    }

    // MARK: stop

    /// Graceful ACPI shutdown with a 180-second timeout before force-killing.
    /// For in-process VMs only; use `sendStopRequest` or `sendStopCommand`
    /// for VMs owned by another process.
    @MainActor
    public func stop(name: String) async throws {
         // In-process VM — use direct ACPI shutdown
         if let running = Self.runningVMs[name], !running.didCleanup {
             await running.performStop(force: false, acpiTimeout: 180)
             return
         }

         // External process — try the control socket
         let dir = try resolveVMDir(name)
         let paths = vmPaths(dir)
         if let state = loadState(paths.state), Self.pidAlive(state.host_pid) {
             if Self.sendStopCommand(vmDir: dir, force: false) {
                 return
             }
         }

         throw VMCtlError.vmNotRunning(name)
     }

    // MARK: forceStop

    /// Immediately powers off an in-process VM.
    @MainActor
    public func forceStop(name: String) async throws {
         // In-process VM
         if let running = Self.runningVMs[name], !running.didCleanup {
             await running.performStop(force: true)
             return
         }

         // External process — try the control socket
         let dir = try resolveVMDir(name)
         let paths = vmPaths(dir)
         if let state = loadState(paths.state), Self.pidAlive(state.host_pid) {
             if Self.sendStopCommand(vmDir: dir, force: true) {
                 return
             }
         }

         throw VMCtlError.vmNotRunning(name)
     }

    // MARK: create

    public func create(
        name: String, cpus: Int = 4, memory: String = "4G", disk: String = "64G",
        networks: [NetworkConfig]? = nil, extraDisks: [(name: String, size: String)]? = nil,
        folder: String = "", opticalDrives: [OpticalDriveConfig]? = nil
    ) throws {
        try checkNewName(name)
        if !folder.isEmpty && !Self.scan().folders.contains(folder) {
            throw VMCtlError.configError("\(folder) is not a folder")
        }
        let parent = folder.isEmpty ? Self.vmctlHome : Self.vmctlHome.appendingPathComponent(folder)
        let vmDir = parent.appendingPathComponent(name)
        guard !FileManager.default.fileExists(atPath: vmDir.path) else {
            throw VMCtlError.vmAlreadyExists(name)
        }

        let memMB = try Self.parseSizeMiB(memory)
        let rootBytes = try Self.parseSizeBytes(disk)
        let nets = networks ?? [NetworkSpec.defaultShared]

        try FileManager.default.createDirectory(
            at: vmDir.appendingPathComponent("mac_addrs"), withIntermediateDirectories: true)

        let vmID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        try vmID.appending("\n").write(
            to: vmDir.appendingPathComponent("vm.uuid"), atomically: true, encoding: .utf8)

        let rootImg = vmDir.appendingPathComponent("vfkit.img")
        FileManager.default.createFile(atPath: rootImg.path, contents: nil)
        let fh = try FileHandle(forWritingTo: rootImg)
        fh.truncateFile(atOffset: UInt64(rootBytes))
        fh.closeFile()

        var cfg = VMConfig(
            vm: VMSettings(name: name, cpus: cpus, memory_mb: memMB,
                           disk: "vfkit.img", efi_store: "efi-variable-store"),
            networks: nets
        )
        cfg.cdroms = opticalDrives

        if let extras = extraDisks {
            var diskConfigs: [ExtraDiskConfig] = []
            for d in extras {
                let imgName = "\(d.name).img"
                let imgPath = vmDir.appendingPathComponent(imgName)
                let bytes = try Self.parseSizeBytes(d.size)
                FileManager.default.createFile(atPath: imgPath.path, contents: nil)
                let dfh = try FileHandle(forWritingTo: imgPath)
                dfh.truncateFile(atOffset: UInt64(bytes))
                dfh.closeFile()
                diskConfigs.append(ExtraDiskConfig(name: d.name, path: imgName))
            }
            cfg.extra_disks = diskConfigs
        }

        try saveConfig(cfg, to: vmDir.appendingPathComponent("vm.yaml"))

        let paths = vmPaths(vmDir)
        for net in nets {
            _ = macForInterface(vmID: paths.vmID, ifname: net.name, macDir: paths.macDir)
        }
    }
}
