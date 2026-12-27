import Foundation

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

    public init(drive: Int, path: String?, boot: Bool) {
        self.drive = drive; self.path = path; self.boot = boot
        self.missing = path.map { !FileManager.default.fileExists(atPath: $0) } ?? false
    }

    /// The disc's path, unless the drive is empty or the file is gone
    var disc: String? { missing ? nil : path }
}

/// The rules for changing a VM's list of drives, the same for all VMs
extension Array where Element == OpticalDriveConfig {
    func check(_ drive: Int) throws {
        guard indices.contains(drive) else {
            throw VMCtlError.disc("there is no optical drive \(drive) (it has \(count), numbered from 0)")
        }
    }

    /// The drive a disc goes into: the given one, else the first empty one,
    /// else drive 0. With newDrive, or if there are none, one is added.
    /// - hasDisc: false to only add an empty drive
    mutating func driveToFill(_ drive: Int?, newDrive: Bool, hasDisc: Bool) throws -> Int {
        if newDrive || isEmpty {
            guard count < VMConfig.maxOpticalDrives else {
                throw VMCtlError.disc("a VM can have \(VMConfig.maxOpticalDrives) optical drives at most")
            }
            append(OpticalDriveConfig())
            return count - 1
        }
        guard hasDisc else {
            throw VMCtlError.disc("give a disc with --cdrom, or --new to add an empty drive")
        }
        if let drive {
            try check(drive)
            return drive
        }
        return firstIndex { $0.path == nil } ?? 0
    }

    /// The drive to eject from: the given one, else the only one with a disc.
    func driveToEmpty(_ drive: Int?) throws -> Int {
        if let drive {
            try check(drive)
            return drive
        }
        let loaded = indices.filter { self[$0].path != nil }
        guard loaded.count < 2 else {
            throw VMCtlError.disc("say which drive with --drive (0 to \(count - 1))")
        }
        let only = loaded.first ?? 0
        try check(only)
        return only
    }

    /// Boot from this drive only; nil: from none.
    mutating func setBootDrive(_ drive: Int?) throws {
        if let drive {
            try check(drive)
            guard self[drive].path != nil else {
                throw VMCtlError.disc("optical drive \(drive) is empty")
            }
        }
        markForBoot(drive)
    }

    /// What --boot and --no-boot do when a disc is inserted; nil changes nothing.
    mutating func setBoot(_ boot: Bool?, drive: Int) {
        if boot == true { markForBoot(drive) }
        if boot == false { self[drive].boot = nil }
    }

    private mutating func markForBoot(_ drive: Int?) {
        for number in indices { self[number].boot = number == drive ? true : nil }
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
            OpticalDrive(drive: n, path: d.path, boot: d.boot == true)
        }
    }

    /// macOS guests boot from their disk only
    public var discBootSupported: Bool { vm.os == nil }

    /// The drive to boot from: it must hold a disc that exists.
    var bootDrive: Int? {
        guard discBootSupported else { return nil }
        return opticalDriveList.first { $0.boot && $0.disc != nil }?.drive
    }
}

extension VMCtl {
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
}
