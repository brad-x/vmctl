import Foundation
import AppKit
import Virtualization

// MARK: - macOS guests

extension VMSettings {
    /// A macOS guest (os: macos in vm.yaml); everything else is a Linux/EFI guest.
    public var isMacOS: Bool { os == "macos" }
}

#if arch(arm64)
extension VMCtl {
    /// Files of a macOS guest, next to vm.yaml. The auxiliary storage (the
    /// guest's NVRAM) is the VM's efi_store.
    static let macAuxiliaryStorage = "auxiliary-storage"
    static let macHardwareModel = "hardware-model"
    static let macMachineIdentifier = "machine-identifier"

    /// Where restore images downloaded by `create --macos` are kept.
    public static var ipswCache: URL { vfkitHome.appendingPathComponent(".ipsw") }

    /// Creates a macOS VM and installs macOS into it from `ipsw` (a local
    /// .ipsw), or from the newest restore image Apple supports on this host,
    /// downloaded to ~/.vfkit/.ipsw. The VM directory is removed again if the
    /// install fails.
    @MainActor
    public func createMacOS(
        name: String, cpus: Int, memory: String, disk: String,
        networks: [NetworkConfig]? = nil, ipsw: String? = nil,
        progress: @escaping (String) -> Void
    ) async throws {
        let vmDir = Self.vfkitHome.appendingPathComponent(name)
        guard !FileManager.default.fileExists(atPath: vmDir.path) else {
            throw VMCtlError.vmAlreadyExists(name)
        }
        let memMB = try Self.parseSizeMiB(memory)
        let rootBytes = try Self.parseSizeBytes(disk)
        let nets = networks ?? [NetworkSpec.defaultShared]

        let ipswURL = try await Self.restoreImageFile(ipsw, progress: progress)
        let image = try await VZMacOSRestoreImage.image(from: ipswURL)
        guard let requirements = image.mostFeaturefulSupportedConfiguration,
              requirements.hardwareModel.isSupported else {
            throw VMCtlError.configError(
                "macOS \(image.buildVersion) can't run on this host (no supported hardware model)")
        }
        guard cpus >= requirements.minimumSupportedCPUCount else {
            throw VMCtlError.configError(
                "macOS \(image.buildVersion) needs at least \(requirements.minimumSupportedCPUCount) CPUs")
        }
        guard UInt64(memMB) * 1024 * 1024 >= requirements.minimumSupportedMemorySize else {
            throw VMCtlError.configError(
                "macOS \(image.buildVersion) needs at least \(requirements.minimumSupportedMemorySize / 1024 / 1024) MB of memory")
        }

        try FileManager.default.createDirectory(
            at: vmDir.appendingPathComponent("mac_addrs"), withIntermediateDirectories: true)
        do {
            let vmID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            try vmID.appending("\n").write(
                to: vmDir.appendingPathComponent("vm.uuid"), atomically: true, encoding: .utf8)

            let rootImg = vmDir.appendingPathComponent("disk.img")
            FileManager.default.createFile(atPath: rootImg.path, contents: nil)
            let fh = try FileHandle(forWritingTo: rootImg)
            fh.truncateFile(atOffset: UInt64(rootBytes))
            fh.closeFile()

            _ = try VZMacAuxiliaryStorage(
                creatingStorageAt: vmDir.appendingPathComponent(Self.macAuxiliaryStorage),
                hardwareModel: requirements.hardwareModel, options: [])
            try requirements.hardwareModel.dataRepresentation.write(
                to: vmDir.appendingPathComponent(Self.macHardwareModel))
            try VZMacMachineIdentifier().dataRepresentation.write(
                to: vmDir.appendingPathComponent(Self.macMachineIdentifier))

            let cfg = VMConfig(
                vm: VMSettings(name: name, cpus: cpus, memory_mb: memMB, disk: "disk.img",
                               efi_store: Self.macAuxiliaryStorage, os: "macos"),
                networks: nets)
            try saveConfig(cfg, to: vmDir.appendingPathComponent("vm.yaml"))
            let paths = vmPaths(vmDir)
            for net in nets {
                _ = macForInterface(vmID: paths.vmID, ifname: net.name, macDir: paths.macDir)
            }

            // The installer needs neither networks nor a display
            let config = try buildMacConfiguration(
                vmCfg: cfg.vm, vmDir: vmDir, diskURL: rootImg, networkAttachments: [],
                sharedFolders: [], extraDisks: [], iso: nil,
                displayWidth: nil, displayHeight: nil)
            let machine = VZVirtualMachine(configuration: config)
            let installer = VZMacOSInstaller(virtualMachine: machine, restoringFromImageAt: ipswURL)
            progress("Installing macOS \(image.operatingSystemVersion.majorVersion).\(image.operatingSystemVersion.minorVersion) (\(image.buildVersion))…")
            var lastPercent = -1
            let observer = installer.progress.observe(\.fractionCompleted) { p, _ in
                let percent = Int(p.fractionCompleted * 100)
                guard percent != lastPercent else { return }
                lastPercent = percent
                progress("Installing: \(percent)%")
            }
            defer { observer.invalidate() }
            try await installer.install()
            if machine.state == .running { try? await machine.stop() }
        } catch {
            try? FileManager.default.removeItem(at: vmDir)
            throw error
        }
    }

    /// A local restore image: the given path, or the newest one Apple
    /// supports on this host, downloaded with curl (resumable) into the cache.
    @MainActor
    static func restoreImageFile(_ path: String?,
                                 progress: @escaping (String) -> Void) async throws -> URL {
        if let path {
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw VMCtlError.configError("No restore image at \(url.path)")
            }
            return url
        }
        progress("Looking up the newest macOS restore image for this Mac…")
        let latest = try await VZMacOSRestoreImage.latestSupported
        try FileManager.default.createDirectory(at: ipswCache, withIntermediateDirectories: true)
        let file = ipswCache.appendingPathComponent(latest.url.lastPathComponent)
        let done = file.appendingPathExtension("complete")
        if FileManager.default.fileExists(atPath: done.path) {
            progress("Using \(file.path)")
            return file
        }
        progress("Downloading \(latest.url.absoluteString) to \(file.path)…")
        let curl = Process()
        curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        curl.arguments = ["--fail", "--location", "--continue-at", "-",
                          "--progress-bar", "--output", file.path, latest.url.absoluteString]
        try curl.run()
        await withCheckedContinuation { cont in
            DispatchQueue.global().async { curl.waitUntilExit(); cont.resume() }
        }
        guard curl.terminationStatus == 0 else {
            throw VMCtlError.configError(
                "Downloading the restore image failed (curl \(curl.terminationStatus)); run create again to resume")
        }
        FileManager.default.createFile(atPath: done.path, contents: nil)
        return file
    }

    /// Virtualization.framework configuration for a macOS guest. It always
    /// has a display, so the guest can be watched in the GUI or reached with
    /// Screen Sharing when started headless.
    func buildMacConfiguration(
        vmCfg: VMSettings, vmDir: URL, diskURL: URL,
        networkAttachments: [(fileHandle: FileHandle, mac: String)],
        sharedFolders: [SharedFolderConfig], extraDisks: [ExtraDiskConfig],
        iso: String?, displayWidth: Int?, displayHeight: Int?
    ) throws -> VZVirtualMachineConfiguration {
        let config = VZVirtualMachineConfiguration()
        config.cpuCount = vmCfg.cpus
        config.memorySize = UInt64(vmCfg.memory_mb) * 1024 * 1024
        config.bootLoader = VZMacOSBootLoader()

        let platform = VZMacPlatformConfiguration()
        guard let modelData = try? Data(contentsOf: vmDir.appendingPathComponent(Self.macHardwareModel)),
              let model = VZMacHardwareModel(dataRepresentation: modelData) else {
            throw VMCtlError.configError("\(vmCfg.name): missing or invalid \(Self.macHardwareModel)")
        }
        guard model.isSupported else {
            throw VMCtlError.configError("\(vmCfg.name): its hardware model isn't supported on this host")
        }
        guard let idData = try? Data(contentsOf: vmDir.appendingPathComponent(Self.macMachineIdentifier)),
              let machineID = VZMacMachineIdentifier(dataRepresentation: idData) else {
            throw VMCtlError.configError("\(vmCfg.name): missing or invalid \(Self.macMachineIdentifier)")
        }
        platform.hardwareModel = model
        platform.machineIdentifier = machineID
        var auxURL = URL(fileURLWithPath: vmCfg.efi_store)
        if !vmCfg.efi_store.hasPrefix("/") { auxURL = vmDir.appendingPathComponent(vmCfg.efi_store) }
        platform.auxiliaryStorage = VZMacAuxiliaryStorage(url: auxURL)
        config.platform = platform

        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]

        var storage: [VZStorageDeviceConfiguration] = []
        let rootAttachment = try VZDiskImageStorageDeviceAttachment(url: diskURL, readOnly: false)
        storage.append(VZVirtioBlockDeviceConfiguration(attachment: rootAttachment))
        if let iso {
            let isoAttachment = try VZDiskImageStorageDeviceAttachment(
                url: URL(fileURLWithPath: iso), readOnly: true)
            storage.append(VZUSBMassStorageDeviceConfiguration(attachment: isoAttachment))
        }
        for d in extraDisks {
            var dpath = URL(fileURLWithPath: d.path)
            if !d.path.hasPrefix("/") { dpath = vmDir.appendingPathComponent(d.path) }
            let att = try VZDiskImageStorageDeviceAttachment(url: dpath, readOnly: false)
            storage.append(VZVirtioBlockDeviceConfiguration(attachment: att))
        }
        config.storageDevices = storage

        config.networkDevices = networkAttachments.map { net in
            let dev = VZVirtioNetworkDeviceConfiguration()
            dev.attachment = VZFileHandleNetworkDeviceAttachment(fileHandle: net.fileHandle)
            if let mac = VZMACAddress(string: net.mac) { dev.macAddress = mac }
            return dev
        }

        config.directorySharingDevices = sharedFolders.map { sf in
            let dev = VZVirtioFileSystemDeviceConfiguration(tag: sf.tag)
            dev.share = VZSingleDirectoryShare(
                directory: VZSharedDirectory(url: URL(fileURLWithPath: sf.path), readOnly: false))
            return dev
        }

        config.socketDevices = [VZVirtioSocketDeviceConfiguration()]

        let audio = VZVirtioSoundDeviceConfiguration()
        let output = VZVirtioSoundDeviceOutputStreamConfiguration()
        output.sink = VZHostAudioOutputStreamSink()
        audio.streams = [output]
        config.audioDevices = [audio]

        // Exact pixels when given, else 1280x800 points at the host's scale
        let graphics = VZMacGraphicsDeviceConfiguration()
        let scale = NSScreen.main?.backingScaleFactor ?? 2.0
        let width = displayWidth ?? Int(1280 * scale)
        let height = displayHeight ?? Int(800 * scale)
        graphics.displays = [VZMacGraphicsDisplayConfiguration(
            widthInPixels: width, heightInPixels: height, pixelsPerInch: scale > 1 ? 220 : 110)]
        config.graphicsDevices = [graphics]

        if #available(macOS 14.0, *) {
            config.keyboards = [VZMacKeyboardConfiguration()]
        } else {
            config.keyboards = [VZUSBKeyboardConfiguration()]
        }
        config.pointingDevices = [VZMacTrackpadConfiguration(),
                                  VZUSBScreenCoordinatePointingDeviceConfiguration()]

        try config.validate()
        return config
    }
}
#endif
