import Foundation
import Virtualization

/// An optical drive in vm.yaml. The VM's drives are numbered from 0; a VM
/// without a cdroms list has one empty drive.
public struct OpticalDriveConfig: Codable, Equatable {
    public var path: String?
    /// Boot from this disc rather than from the disks
    public var boot: Bool?
    public init(path: String? = nil, boot: Bool? = nil) { self.path = path; self.boot = boot }
}

/// An optical drive as `vmctl list --json` and `qemuctl list --json` report it.
public struct OpticalDrive: Codable, Equatable, Identifiable {
    public let drive: Int
    public let path: String?
    public let boot: Bool
    /// The disc's file is gone
    public let missing: Bool
    public var id: Int { drive }

    public init(drive: Int, path: String?, boot: Bool, missing: Bool) {
        self.drive = drive; self.path = path; self.boot = boot; self.missing = missing
    }
}

extension VMConfig {
    public static let maxOpticalDrives = 4

    public var opticalDrives: [OpticalDriveConfig] {
        get { vm.isDocker ? [] : cdroms ?? [OpticalDriveConfig()] }
        set { cdroms = newValue }
    }

    public var opticalDriveList: [OpticalDrive] {
        opticalDrives.enumerated().map { n, d in
            OpticalDrive(drive: n, path: d.path, boot: d.boot == true,
                         missing: d.path.map { !FileManager.default.fileExists(atPath: $0) } ?? false)
        }
    }

    /// macOS guests boot from their disk only
    public var discBootSupported: Bool { vm.os == nil }

    /// The drive to boot from: it must hold a disc that exists.
    var bootDrive: Int? {
        guard discBootSupported else { return nil }
        return opticalDriveList.first { $0.boot && $0.path != nil && !$0.missing }?.drive
    }
}

/// The discs of one start, in the order the guest finds them: the one to boot
/// from first.
struct DiscSet {
    var devices: [(drive: Int, configuration: VZUSBMassStorageDeviceConfiguration)] = []

    init() {}

    /// - iso: one more disc, for this start only
    init(_ cfg: VMConfig, iso: String?, log: (String) -> Void) throws {
        var drives = cfg.opticalDriveList.filter { $0.path != nil }
        for d in drives where d.missing {
            log("Optical drive \(d.drive) starts empty: there is no file \(d.path!)")
        }
        drives.removeAll { $0.missing }
        if let boot = cfg.bootDrive, let i = drives.firstIndex(where: { $0.drive == boot }) {
            drives.insert(drives.remove(at: i), at: 0)
        }
        devices = try drives.map { ($0.drive, try VMCtl.discConfiguration($0.path!)) }
        if let iso { devices.append((-1, try VMCtl.discConfiguration(iso))) }
    }

    /// The controller is there without discs too, so that one can be inserted
    /// while the VM runs.
    var controller: VZXHCIControllerConfiguration {
        let controller = VZXHCIControllerConfiguration()
        controller.usbDevices = devices.map { $0.configuration }
        return controller
    }
}

extension RunningVM {
    /// Find the discs the VM started with on its USB controller.
    func adoptDiscs(_ set: DiscSet) {
        let devices = machine.usbControllers.first?.usbDevices ?? []
        for (drive, configuration) in set.devices {
            discs[drive] = devices.first { $0.uuid == configuration.uuid }
        }
    }

    /// Put a disc into a drive while the VM runs, or take it out (nil).
    @MainActor
    func changeDisc(drive: Int, path: String?) async throws {
        switch machine.state {
        case .running, .paused: break
        case .stopping, .stopped, .error: return    // only the config is left to change
        default: throw VMCtlError.disc("\(name) is still starting: try again in a moment")
        }
        guard let controller = machine.usbControllers.first else {
            throw VMCtlError.disc("\(name) has no USB controller for discs: restart it first")
        }
        // Opens the file, so a bad one fails before the old disc is out
        let new = try path.map { VZUSBMassStorageDevice(configuration: try VMCtl.discConfiguration($0)) }
        if let old = discs[drive] {
            do {
                try await controller.detach(device: old)
            } catch let error as VZError where error.code == .deviceNotFound {
                // Already gone
            }
            discs[drive] = nil
            // The guest should see the old disc leave before the next one comes
            if new != nil { try await Task.sleep(nanoseconds: 500_000_000) }
        }
        if let new {
            try await controller.attach(device: new)
            discs[drive] = new
        }
        logLine("Optical drive \(drive): \(path ?? "empty")")
    }
}

extension VMCtl {
    static func discConfiguration(_ path: String) throws -> VZUSBMassStorageDeviceConfiguration {
        do {
            return VZUSBMassStorageDeviceConfiguration(attachment: try VZDiskImageStorageDeviceAttachment(
                url: URL(fileURLWithPath: path), readOnly: true))
        } catch {
            throw VMCtlError.disc("cannot use \(path) as a disc: \(error.localizedDescription)")
        }
    }

    /// The absolute path of a disc image that can be read.
    public static func checkDisc(_ path: String) throws -> String {
        let url = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath).standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else { throw VMCtlError.disc("there is no file \(url.path)") }
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            throw VMCtlError.disc("cannot read \(url.path)")
        }
        return url.path
    }

    /// One --cdrom value, as qemuctl takes it: FILE, path=FILE[,boot=on|off],
    /// or "empty" for an empty drive.
    public static func parseCDROM(_ spec: String) throws -> OpticalDriveConfig {
        if spec == "empty" { return OpticalDriveConfig() }
        var path = spec, boot = false
        for (suffix, on) in [(",boot=on", true), (",boot=off", false)] where path.hasSuffix(suffix) {
            path.removeLast(suffix.count)
            boot = on
            break
        }
        if path.hasPrefix("path=") { path.removeFirst("path=".count) }
        return OpticalDriveConfig(path: try checkDisc(path), boot: boot ? true : nil)
    }

    private func editDrives(_ name: String, _ change: (inout [OpticalDriveConfig], VMConfig) async throws -> Void) async throws {
        let url = try resolveVMDir(name).appendingPathComponent("vm.yaml")
        var cfg = try loadConfig(url)
        guard !cfg.vm.isDocker else { throw VMCtlError.disc("Docker hosts have no optical drives") }
        var drives = cfg.opticalDrives
        try await change(&drives, cfg)
        // Read again: the change may have taken a while
        cfg = try loadConfig(url)
        cfg.opticalDrives = drives
        try saveConfig(cfg, to: url)
    }

    private static func check(_ drive: Int, in drives: [OpticalDriveConfig]) throws {
        guard drives.indices.contains(drive) else {
            throw VMCtlError.disc("there is no optical drive \(drive) (it has \(drives.count), numbered from 0)")
        }
    }

    /// Insert a disc, in a running VM right away, and save it. Without a drive
    /// it goes into the first empty one, else into drive 0; with newDrive into
    /// an added one, which may stay empty. Returns the drive.
    @MainActor @discardableResult
    public func insertDisc(name: String, path: String?, drive: Int? = nil, newDrive: Bool = false,
                           boot: Bool? = nil) async throws -> Int {
        let path = try path.map { try Self.checkDisc($0) }
        var target = 0
        try await editDrives(name) { drives, cfg in
            if newDrive || drives.isEmpty {
                guard drives.count < VMConfig.maxOpticalDrives else {
                    throw VMCtlError.disc("a VM can have \(VMConfig.maxOpticalDrives) optical drives at most")
                }
                target = drives.count
                drives.append(OpticalDriveConfig())
            } else if path == nil {
                throw VMCtlError.disc("give a disc with --cdrom, or --new to add an empty drive")
            } else if let drive {
                try Self.check(drive, in: drives)
                target = drive
            } else {
                target = drives.firstIndex { $0.path == nil } ?? 0
            }
            guard boot != true || cfg.discBootSupported else {
                throw VMCtlError.disc("macOS guests can't boot from a disc")
            }
            if path != nil { try await changeLiveDisc(name, drive: target, path: path) }
            drives[target].path = path
            if boot == true {
                for i in drives.indices { drives[i].boot = i == target ? true : nil }
            } else if boot == false {
                drives[target].boot = nil
            }
        }
        return target
    }

    /// Eject a disc, from a running VM right away, and save that. Without a
    /// drive: from the only one with a disc. Returns the drive.
    @MainActor @discardableResult
    public func ejectDisc(name: String, drive: Int? = nil) async throws -> Int {
        var target = 0
        try await editDrives(name) { drives, _ in
            let loaded = drives.indices.filter { drives[$0].path != nil }
            guard drive != nil || loaded.count < 2 else {
                throw VMCtlError.disc("say which drive with --drive (0 to \(drives.count - 1))")
            }
            target = drive ?? loaded.first ?? 0
            try Self.check(target, in: drives)
            try await changeLiveDisc(name, drive: target, path: nil)
            drives[target] = OpticalDriveConfig()
        }
        return target
    }

    /// Remove a drive from a stopped VM.
    @MainActor
    public func removeDrive(name: String, drive: Int) async throws {
        guard !isRunning(dir: try resolveVMDir(name)) else {
            throw VMCtlError.disc("stop the VM to remove a drive")
        }
        try await editDrives(name) { drives, _ in
            try Self.check(drive, in: drives)
            drives.remove(at: drive)
        }
    }

    /// Boot from the disc in a drive from the next start on; nil: from the
    /// disk, as usual.
    @MainActor
    public func setBootDrive(name: String, drive: Int?) async throws {
        try await editDrives(name) { drives, cfg in
            if let drive {
                guard cfg.discBootSupported else {
                    throw VMCtlError.disc("macOS guests can't boot from a disc")
                }
                try Self.check(drive, in: drives)
                guard drives[drive].path != nil else {
                    throw VMCtlError.disc("optical drive \(drive) is empty")
                }
            }
            for i in drives.indices { drives[i].boot = i == drive ? true : nil }
        }
    }

    /// Change a disc in the VM if it runs: here, or in the process that owns it.
    @MainActor
    private func changeLiveDisc(_ name: String, drive: Int, path: String?) async throws {
        if let running = Self.runningVMs[name], !running.didCleanup {
            try await running.changeDisc(drive: drive, path: path)
            return
        }
        let dir = try resolveVMDir(name)
        guard let state = loadState(vmPaths(dir).state), Self.pidAlive(state.host_pid) else { return }
        // An older vmctl takes every command it doesn't know for STOP
        guard state.live_discs == true else {
            throw VMCtlError.disc("\(name) was started by an older vmctl: restart it to change discs while it runs")
        }
        // It listens once the VM has started, and until it stops
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("vm.ctl").path) else {
            throw VMCtlError.disc("\(name) is starting or stopping: try again in a moment")
        }
        let reply = await Task.detached {
            Self.controlRequest(vmDir: dir, "DISC \(drive) \(path ?? "")\n", timeout: 30)
        }.value
        guard reply == "DONE" else {
            throw VMCtlError.disc(reply?.replacingOccurrences(of: "ERROR:", with: "")
                                  ?? "\(name) did not answer")
        }
    }
}
