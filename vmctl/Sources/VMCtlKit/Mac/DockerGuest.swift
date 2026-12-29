import Foundation
import Virtualization

// MARK: - Docker hosts
//
// A Docker host is a VM that runs Docker and nothing else. Its system is Fedora
// CoreOS, which comes with Docker and updates itself:
//
// - system.img is the system disk, made from Fedora's image (CoreOSImage). All
//   that vmctl adds is in the setup that the guest applies at its first start
//   (DockerSetup). Nothing on this disk is worth keeping: when the setup
//   changes, the disk is made again.
// - data.img holds /var/lib/docker, so all images, containers and volumes.
// - dockerd is reached over vsock port 2375; the process that runs the VM
//   relays docker.sock in the VM's folder to it (DockerRelay).

extension VMCtl {
    /// The vsock port dockerd's socket is relayed on in the guest.
    public static let dockerVsockPort: UInt32 = 2375

    /// The virtiofs tag of the home folder share.
    static let dockerHomeTag = "vmctl-home"

    /// The virtiofs tag of the Rosetta share (Apple silicon).
    static let rosettaTag = "rosetta"

    /// Whether Rosetta for Linux can be shared into a VM: Apple silicon with
    /// Rosetta installed.
    public static var rosettaAvailable: Bool {
        #if arch(arm64)
        return VZLinuxRosettaDirectoryShare.availability == .installed
        #else
        return false
        #endif
    }

    /// Why Rosetta isn't shared, for the log.
    static var rosettaStatus: String {
        #if arch(arm64)
        return VZLinuxRosettaDirectoryShare.availability == .notInstalled
            ? "not installed (softwareupdate --install-rosetta)" : "not supported"
        #else
        return "not available on Intel Macs"
        #endif
    }

    /// Asks macOS to install Rosetta (it shows its own dialog) if it's
    /// missing on Apple silicon. Returns whether it's there afterwards.
    @discardableResult
    public static func installRosettaIfNeeded() -> Bool {
        #if arch(arm64)
        guard VZLinuxRosettaDirectoryShare.availability == .notInstalled else { return rosettaAvailable }
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            VZLinuxRosettaDirectoryShare.installRosetta { _ in done.signal() }
        }
        if Thread.isMainThread {
            while done.wait(timeout: .now()) == .timedOut {
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            }
        } else {
            done.wait()
        }
        return rosettaAvailable
        #else
        return false
        #endif
    }

    /// The socket a Docker host's dockerd is reached at on the Mac.
    public static func dockerSocket(vmDir: URL) -> URL {
        vmDir.appendingPathComponent("docker.sock")
    }

    // MARK: create

    /// Creates a Docker host: its system, for which Fedora's image is downloaded
    /// if needed, and the empty data disk that the guest formats.
    public func createDocker(
        name: String, cpus: Int = 4, memory: String = "4G", disk: String = "64G",
        networks: [NetworkConfig]? = nil, folder: String = "", shareHome: Bool = true,
        progress: (DockerProgress) -> Void = { _ in }
    ) throws {
        if let existing = dockerHosts().first {
            throw VMCtlError.configError("There's already a Docker host, \(existing); vmctl runs one")
        }
        try checkNewName(name)
        if !folder.isEmpty && !Self.scan().folders.contains(folder) {
            throw VMCtlError.configError("\(folder) is not a folder")
        }
        let parent = folder.isEmpty ? Self.vmctlHome : Self.vmctlHome.appendingPathComponent(folder)
        let vmDir = parent.appendingPathComponent(name)
        let socket = Self.dockerSocket(vmDir: vmDir).path
        guard socket.utf8.count < 104 else {
            throw VMCtlError.configError("The Docker socket path \(socket) is too long for a Unix socket (104 bytes); use a shorter name or folder")
        }
        let memMB = try Self.parseSizeMiB(memory)
        let diskBytes = try Self.parseSizeBytes(disk)
        let nets = networks ?? [NetworkSpec.defaultShared]

        #if arch(arm64)
        if !Self.rosettaAvailable {
            progress(.init("Installing Rosetta, for x86-64 images…"))
            if !Self.installRosettaIfNeeded() {
                progress(.init("Rosetta isn't installed: only arm64 images will run"))
            }
        }
        #endif

        // First, so that nothing else is there if it's interrupted
        let image = try CoreOSImage.get(newest: true, progress: progress)

        try FileManager.default.createDirectory(
            at: vmDir.appendingPathComponent("mac_addrs"), withIntermediateDirectories: true)
        do {
            let vmID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            try vmID.appending("\n").write(
                to: vmDir.appendingPathComponent("vm.uuid"), atomically: true, encoding: .utf8)

            let dataImg = vmDir.appendingPathComponent("data.img")
            FileManager.default.createFile(atPath: dataImg.path, contents: nil)
            let fh = try FileHandle(forWritingTo: dataImg)
            fh.truncateFile(atOffset: UInt64(diskBytes))
            fh.closeFile()

            var cfg = VMConfig(
                vm: VMSettings(name: name, cpus: cpus, memory_mb: memMB, disk: "data.img",
                               efi_store: "", os: "docker"),
                networks: nets)
            cfg.docker = DockerSettings(share_home: shareHome)
            try saveConfig(cfg, to: vmDir.appendingPathComponent("vm.yaml"))
            let paths = vmPaths(vmDir)
            for net in nets {
                _ = macForInterface(vmID: paths.vmID, ifname: net.name, macDir: paths.macDir)
            }
            try prepareDockerSystem(name: name, from: image, progress: progress)
        } catch {
            try? FileManager.default.removeItem(at: vmDir)
            throw error
        }
    }

    // MARK: Settings

    /// The Docker hosts' names (vmctl makes one, but a copied VM directory
    /// could add another).
    public func dockerHosts() -> [String] {
        Self.scan().vms.compactMap { dir in
            guard let cfg = try? loadConfig(dir.appendingPathComponent("vm.yaml")),
                  cfg.vm.isDocker else { return nil }
            return cfg.vm.name
        }
    }


    /// The size of a Docker host's data disk (/var/lib/docker), in bytes.
    public func dockerDataSize(name: String) throws -> UInt64 {
        let dir = try resolveVMDir(name)
        let cfg = try loadConfig(dir.appendingPathComponent("vm.yaml"))
        let disk = cfg.vm.disk.hasPrefix("/") ? URL(fileURLWithPath: cfg.vm.disk)
            : dir.appendingPathComponent(cfg.vm.disk)
        let attrs = try FileManager.default.attributesOfItem(atPath: disk.path)
        return (attrs[.size] as? NSNumber)?.uint64Value ?? 0
    }

    /// Changes a stopped Docker host's data disk size (grow only: the guest
    /// grows the file system at its next start) and home folder share.
    public func updateDocker(name: String, dataSize: String? = nil, shareHome: Bool? = nil,
                             idleMinutes: Int? = nil) throws {
        let dir = try resolveVMDir(name)
        let cfgPath = dir.appendingPathComponent("vm.yaml")
        var cfg = try loadConfig(cfgPath)
        guard cfg.vm.isDocker, cfg.docker != nil else {
            throw VMCtlError.configError("\(name) isn't a Docker host")
        }
        guard !isRunning(dir: dir) else {
            throw VMCtlError.configError("\(name) is running: stop it first")
        }
        if let dataSize {
            let bytes = UInt64(try Self.parseSizeBytes(dataSize))
            let current = try dockerDataSize(name: name)
            if bytes < current {
                throw VMCtlError.configError(
                    "The data disk can only grow: it's \(Self.formatSize(current)) now")
            }
            if bytes > current {
                let disk = cfg.vm.disk.hasPrefix("/") ? URL(fileURLWithPath: cfg.vm.disk)
                    : dir.appendingPathComponent(cfg.vm.disk)
                let fh = try FileHandle(forWritingTo: disk)
                defer { fh.closeFile() }
                try fh.truncate(atOffset: bytes)
            }
        }
        if shareHome != nil || idleMinutes != nil {
            if let shareHome { cfg.docker?.share_home = shareHome }
            if let idleMinutes {
                guard idleMinutes >= 0 else {
                    throw VMCtlError.configError("The idle time is in minutes, 0 or more")
                }
                cfg.docker?.idle_minutes = idleMinutes
            }
            try saveConfig(cfg, to: cfgPath)
        }
    }

    /// "64 GB", "1.5 TB", "512 MB"
    public static func formatSize(_ bytes: UInt64) -> String {
        let mb = Double(bytes) / 1_048_576
        if mb >= 1_048_576 { return String(format: "%g TB", (mb / 1_048_576 * 10).rounded() / 10) }
        if mb >= 1024 { return String(format: "%g GB", (mb / 1024 * 10).rounded() / 10) }
        return String(format: "%g MB", mb.rounded())
    }

    // MARK: Guest configuration

    /// The user's home folder, shared into the guest at the same path.
    static var hostHome: String {
        ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
    }

    /// The guest's host name: the VM name in lower case, letters, digits and
    /// dashes only.
    static func guestHostname(_ name: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-")
        let h = String(name.lowercased().map { allowed.contains($0) ? $0 : "-" })
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return h.isEmpty ? "docker" : String(h.prefix(63))
    }

    /// A value for a shell variable assignment, in single quotes.
    static func shellValue(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The binfmt_misc rule handing x86-64 ELF programs to Rosetta (Apple's,
    /// from "Running Intel binaries in Linux VMs with Rosetta"; the kernel
    /// decodes the \x escapes).
    static let rosettaBinfmt = ":rosetta:M::"
        + "\\x7fELF\\x02\\x01\\x01\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x02\\x00\\x3e\\x00:"
        + "\\xff\\xff\\xff\\xff\\xff\\xfe\\xfe\\x00\\xff\\xff\\xff\\xff\\xff\\xff\\xff\\xff\\xfe\\xff\\xff\\xff:"
        + "/var/mnt/rosetta/rosetta:CF"

    // MARK: VZ configuration

    /// Virtualization.framework configuration for a Docker host: the system and
    /// data disks, networks, the home folder share, vsock and a serial console
    /// into the log.
    func buildDockerConfiguration(
        vmCfg: VMSettings, docker: DockerSettings, vmDir: URL, diskURL: URL,
        networkAttachments: [(fileHandle: FileHandle, mac: String)],
        sharedFolders: [SharedFolderConfig], logFH: FileHandle
    ) throws -> VZVirtualMachineConfiguration {
        let rosetta = Self.rosettaAvailable
        logFH.write(Data("[vmctl] Rosetta: \(rosetta ? "shared" : Self.rosettaStatus)\n".utf8))

        let config = VZVirtualMachineConfiguration()
        config.cpuCount = vmCfg.cpus
        config.memorySize = UInt64(vmCfg.memory_mb) * 1024 * 1024

        let system = DockerSystem(vmDirectory: vmDir)
        let boot = VZEFIBootLoader()
        boot.variableStore = VZEFIVariableStore(url: system.firmwareSettings)
        config.bootLoader = boot
        config.platform = VZGenericPlatformConfiguration()

        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]

        let data = VZVirtioBlockDeviceConfiguration(
            attachment: try VZDiskImageStorageDeviceAttachment(url: diskURL, readOnly: false))
        data.blockDeviceIdentifier = DockerSetup.dataDiskID
        config.storageDevices = [
            VZVirtioBlockDeviceConfiguration(
                attachment: try VZDiskImageStorageDeviceAttachment(url: system.disk, readOnly: false)),
            data,
        ]

        config.networkDevices = networkAttachments.map { net in
            let dev = VZVirtioNetworkDeviceConfiguration()
            dev.attachment = VZFileHandleNetworkDeviceAttachment(fileHandle: net.fileHandle)
            if let mac = VZMACAddress(string: net.mac) { dev.macAddress = mac }
            return dev
        }

        var shares: [VZDirectorySharingDeviceConfiguration] = []
        if docker.share_home {
            let dev = VZVirtioFileSystemDeviceConfiguration(tag: Self.dockerHomeTag)
            dev.share = VZSingleDirectoryShare(
                directory: VZSharedDirectory(url: URL(fileURLWithPath: Self.hostHome), readOnly: false))
            shares.append(dev)
        }
        #if arch(arm64)
        if rosetta {
            let dev = VZVirtioFileSystemDeviceConfiguration(tag: Self.rosettaTag)
            dev.share = try VZLinuxRosettaDirectoryShare()
            shares.append(dev)
        }
        #endif
        for sf in sharedFolders {
            let dev = VZVirtioFileSystemDeviceConfiguration(tag: sf.tag)
            dev.share = VZSingleDirectoryShare(
                directory: VZSharedDirectory(url: URL(fileURLWithPath: sf.path), readOnly: false))
            shares.append(dev)
        }
        config.directorySharingDevices = shares

        config.socketDevices = [VZVirtioSocketDeviceConfiguration()]
        config.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]

        let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
        serial.attachment = VZFileHandleSerialPortAttachment(
            fileHandleForReading: Pipe().fileHandleForReading, fileHandleForWriting: logFH)
        config.serialPorts = [serial]

        try config.validate()
        return config
    }
}
