import Foundation
import AppKit
import Virtualization

// Virtualization.framework VMs: their processes, configuration and commands

extension VMCtl {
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

        // Until a RunningVM takes the helpers over, a start that fails stops them
        var helpers: [Process] = []
        var handedOver = false
        defer {
            if !handedOver {
                for helper in helpers where helper.isRunning { helper.terminate() }
                try? FileManager.default.removeItem(atPath: tmpDir)
            }
        }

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
            helpers.append(proc)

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
            discs = try DiscSet(cfg, iso: iso, log: log)
        }
        if vmCfg.isDocker {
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
        } else if vmCfg.isMacOS {
            #if arch(arm64)
            vzConfig = try buildMacConfiguration(
                vmCfg: vmCfg, vmDir: dir, diskURL: diskURL,
                networkAttachments: networkInfos.map { ($0.fileHandle, $0.mac) },
                sharedFolders: cfg.shared_folders ?? [],
                extraDisks: cfg.extra_disks ?? [],
                discs: discs, displayWidth: displayWidth, displayHeight: displayHeight)
            #else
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
        handedOver = true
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

// MARK: - String Helpers

extension StringProtocol {
    func leftPad(toLength len: Int, with char: Character) -> String {
        let s = String(self)
        return s.count >= len ? s : String(repeating: char, count: len - s.count) + s
    }
}
