import Foundation
import Yams

// Changing the discs of a QEMU VM: in its settings, and at once if it runs.

/// What happened when a disc was inserted or ejected
public struct DiscChange {
    public let drive: Int
    /// The guest was still using the old disc, and it was taken out anyway
    public let forced: Bool
}

extension QEMUVM {
    /// Whether it can boot from a disc: a Quadra picks its startup disk itself.
    public var discBootSupported: Bool { config.architectureName != QEMUArchitecture.m68k.rawValue }

    /// Insert a disc and save that. See driveToFill for which drive it gets.
    /// - path: nil to add an empty drive
    /// - boot: whether to boot from it; nil leaves the drive as it is
    public func insertDisc(_ path: String?, drive: Int?, newDrive: Bool, boot: Bool?) throws -> DiscChange {
        let path = try path.map(VMCtl.checkDisc)
        var drives = savedDrives
        let target = try drives.driveToFill(drive, newDrive: newDrive, hasDisc: path != nil)
        if boot == true { try checkDiscBoot() }

        let forced = try whileRunning { qemu in
            if let path { return try qemu.changeDisc(inDrive: target, to: path) }
            try qemu.addOpticalDriveIfMissing(target)
            return false
        }
        drives[target].path = path
        drives.setBoot(boot, drive: target)
        try save(drives)
        return DiscChange(drive: target, forced: forced)
    }

    /// Eject a disc and save that. Without a drive: from the only one with a disc.
    public func ejectDisc(drive: Int?) throws -> DiscChange {
        var drives = savedDrives
        let target = try drives.driveToEmpty(drive)
        let forced = try whileRunning { try $0.changeDisc(inDrive: target, to: nil) }
        drives[target] = OpticalDriveConfig()
        try save(drives)
        return DiscChange(drive: target, forced: forced)
    }

    /// Remove a drive from a stopped VM. Without a drive: its only one.
    /// Returns which one it was.
    public func removeDrive(_ drive: Int?) throws -> Int {
        guard !isRunning else { throw VMCtlError.disc("stop the VM to remove a drive") }
        var drives = savedDrives
        guard drive != nil || drives.count < 2 else {
            throw VMCtlError.disc("say which drive with --drive (0 to \(drives.count - 1))")
        }
        let target = drive ?? 0
        try drives.check(target)
        drives.remove(at: target)
        try save(drives)
        return target
    }

    /// Boot from the disc in a drive from the next start on; nil: from the
    /// disks, as usual.
    public func setBootDrive(_ drive: Int?) throws {
        if drive != nil { try checkDiscBoot() }
        var drives = savedDrives
        try drives.setBootDrive(drive)
        try save(drives)
    }

    private func checkDiscBoot() throws {
        guard discBootSupported else {
            throw VMCtlError.disc("this kind of Mac chooses its startup disk itself")
        }
    }

    // MARK: Settings

    private var savedDrives: [OpticalDriveConfig] {
        config.opticalDrives.map { OpticalDriveConfig(path: $0.path, boot: $0.boot ? true : nil) }
    }

    private func save(_ drives: [OpticalDriveConfig]) throws {
        var file = try QEMUConfigFile(in: directory)
        file.set(.optical, to: Node(drives.map(Self.setting(for:))))
        try file.save()
    }

    private static func setting(for drive: OpticalDriveConfig) -> Node {
        var pairs: [(Node, Node)] = []
        if let path = drive.path { pairs.append(("PATH", .text(path))) }
        if drive.boot == true { pairs.append(("BOOT", .flag(true))) }
        return Node(pairs)
    }

    // MARK: Running VMs

    /// Make a change in the VM's QEMU. Does nothing if the VM is stopped or on
    /// its way out: then the settings are all there is to change.
    private func whileRunning(_ change: (QMPClient) throws -> Bool) throws -> Bool {
        guard isRunning else { return false }
        do {
            return try change(QMPClient(socket: path("qmp.sock")))
        } catch QMPClient.Failure.shuttingDown {
            return false
        }
    }
}

// MARK: - Optical drives in a running QEMU

extension QMPClient {
    private struct Drive {
        /// QEMU's path of the drive
        var device: String
        var disc: String?
    }

    /// How long a guest gets to let go of a disc before it's taken out anyway
    private static let releaseTime: TimeInterval = 6

    /// Put a disc into a drive, or take it out (nil), and check that QEMU did.
    /// Returns whether the guest was still using the old one.
    func changeDisc(inDrive number: Int, to path: String?) throws -> Bool {
        if path != nil { try addOpticalDriveIfMissing(number) }
        guard let drive = try opticalDrive(number) else { return false }

        let forced: Bool
        if let path {
            forced = try onceReleased { force in
                try run("blockdev-change-medium", ["id": drive.device, "filename": path,
                                                   "read-only-mode": "read-only", "force": force])
            }
        } else {
            guard drive.disc != nil else { return false }
            forced = try onceReleased { force in
                try run("eject", ["id": drive.device, "force": force])
            }
        }

        let disc = try opticalDrive(number)?.disc
        guard disc == path else {
            throw VMCtlError.disc("QEMU still has \(disc ?? "no disc") in drive \(number)")
        }
        return forced
    }

    /// A drive that was added to the settings after the start isn't there yet.
    /// It goes on the USB controller.
    func addOpticalDriveIfMissing(_ number: Int) throws {
        guard try opticalDrive(number) == nil else { return }

        let devices = try run("qom-list", ["path": "/machine/peripheral"]) as? [[String: Any]] ?? []
        guard devices.contains(where: { $0["name"] as? String == "usb-controller-0" }) else {
            throw VMCtlError.disc("this kind of VM can only get another drive while it is stopped")
        }
        let answer = try runMonitorCommand("drive_add 0 if=none,media=cdrom,id=cdrom\(number)")
        guard answer == "OK" else {
            throw VMCtlError.disc(answer.isEmpty ? "QEMU did not add the drive" : answer)
        }
        do {
            try run("device_add", ["driver": "usb-storage", "drive": "cdrom\(number)", "removable": true,
                                   "bus": "usb-controller-0.0", "id": "cdrom\(number)-usb"])
        } catch {
            _ = try? runMonitorCommand("drive_del cdrom\(number)")
            throw error
        }
    }

    private func opticalDrive(_ number: Int) throws -> Drive? {
        let all = try run("query-block") as? [[String: Any]] ?? []
        guard let drive = all.first(where: { $0["device"] as? String == "cdrom\(number)" }),
              let device = drive["qdev"] as? String else { return nil }
        let inserted = drive["inserted"] as? [String: Any]
        return Drive(device: device, disc: inserted?["file"] as? String)
    }

    /// A guest locks the drive while it uses a disc; Linux does so as soon as
    /// it has seen one. QEMU then refuses, but asks the guest to open the
    /// drive, which it does a moment later: so try again, and in the end
    /// insist. Returns whether that was necessary.
    private func onceReleased(_ action: (_ force: Bool) throws -> Void) throws -> Bool {
        let deadline = Date().addingTimeInterval(Self.releaseTime)
        while Date() < deadline {
            do {
                try action(false)
                return false
            } catch Failure.refused(let reason) where reason.contains("locked") || reason.contains("not open") {
                Thread.sleep(forTimeInterval: 0.3)
            }
        }
        try action(true)
        return true
    }

    /// For what QEMU offers only in its monitor for people
    private func runMonitorCommand(_ command: String) throws -> String {
        let answer = try run("human-monitor-command", ["command-line": command]) as? String
        return (answer ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
