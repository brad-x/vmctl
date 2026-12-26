import Foundation

/// The order in which a VM's firmware tries its boot devices.
public enum QEMUBootOrder: Equatable {
    /// Up to the firmware, the usual case. UEFI has a list of its own, with
    /// what the installed systems have put there.
    case firmwareDecides
    /// The disc in this drive, then the disks. The disks have to be named too:
    /// UEFI forgets an installed system whose disk isn't.
    case disc(drive: Int)
    /// The disks, then the discs. UEFI saves the order it is given, so the
    /// first start after one from a disc has to put the disks back in front.
    case disksAgain

    /// Is in the VM's directory from a start from a disc until the next start
    /// without one
    static let markerFile = "booted-from-disc"

    init(for config: QEMUConfig, architecture: QEMUArchitecture, in directory: URL) {
        let marker = directory.appendingPathComponent(Self.markerFile).path
        let bootDrive = config.opticalDrives.first { $0.boot && $0.disc != nil }

        // A Quadra picks its startup disk by itself
        if let bootDrive, architecture != .m68k {
            self = .disc(drive: bootDrive.drive)
        } else if FileManager.default.fileExists(atPath: marker) {
            self = .disksAgain
        } else {
            self = .firmwareDecides
        }
    }

    /// The number of the drive to boot from
    var disc: Int? {
        if case .disc(let drive) = self { return drive }
        return nil
    }
}

extension QEMUCommandBuilder {
    /// The older Macs' firmware doesn't take an order from QEMU.
    private var setsBootOrder: Bool {
        bootOrder != .firmwareDecides && (architecture == .x86 || architecture == .arm)
    }

    // MARK: Disks

    private var diskDevice: String {
        switch architecture {
        case .x86, .arm: return "virtio-blk-pci"
        case .powerPC: return "ide-hd"
        case .m68k: return "scsi-hd"
        }
    }

    mutating func addDisks() {
        for (number, disk) in (config.disks ?? []).enumerated() {
            let file = disk.hasPrefix("/") ? disk : path(disk)
            arguments.add("-drive", "if=none,media=disk,id=disk\(number),file=\(file.asQEMUValue)"
                + ",discard=unmap,cache=writeback")
            addDiskDevice("\(diskDevice),drive=disk\(number)", place: number)
        }
    }

    mutating func addPhysicalDisks() {
        let numberOfImages = config.disks?.count ?? 0
        for (number, disk) in (config.physicalDisks ?? []).enumerated() {
            let file = host.deviceFile(forDisk: disk)
            arguments.add("-drive", "if=none,format=raw,media=disk,id=physical_disk\(number)"
                + ",file=\(file.asQEMUValue),discard=unmap")
            addDiskDevice("scsi-hd,drive=physical_disk\(number)", place: numberOfImages + number)
        }
    }

    private mutating func addDiskDevice(_ device: String, place: Int) {
        // 0 is for the disc to boot from
        arguments.addDevice(setsBootOrder ? "\(device),bootindex=\(place + 1)" : device)
    }

    // MARK: Optical drives

    /// The first drive is one of the machine's built-in devices. The others
    /// come after the disks, so that adding one doesn't move a disk.
    mutating func addOpticalDrives(besidesFirst: Bool) {
        let drives = opticalDrivesInOrder
        for (place, drive) in drives.enumerated() where (place > 0) == besidesFirst {
            addOpticalDrive(drive, place: place)
        }
    }

    /// By number, but on some computers the one to boot from has to be first:
    /// a Power Mac only starts from its first one. On ARM, a second drive is
    /// behind a USB hub, where the firmware can't be told to start from it.
    private var opticalDrivesInOrder: [OpticalDrive] {
        var drives = config.opticalDrives
        if architecture == .powerPC || architecture == .arm,
           let place = drives.firstIndex(where: { $0.drive == bootOrder.disc }) {
            drives.insert(drives.remove(at: place), at: 0)
        }
        return drives
    }

    private mutating func addOpticalDrive(_ drive: OpticalDrive, place: Int) {
        var device = "\(opticalDevice(place: place)),drive=cdrom\(drive.drive)"
        if architecture == .arm {
            device += ",removable=true,bus=usb-controller-0.0"
        }
        if setsBootOrder && drive.drive == bootOrder.disc {
            device += ",bootindex=0"
        } else if setsBootOrder && bootOrder == .disksAgain && drive.disc != nil {
            device += ",bootindex=\(100 + place)"     // after all disks
        }
        arguments.addDevice(device)

        var contents = "if=none,media=cdrom,id=cdrom\(drive.drive)"
        if let disc = drive.disc {
            contents += ",file=\(disc.asQEMUValue)"
        } else if let path = drive.path {
            warnings.append("optical drive \(drive.drive) starts empty: there is no file \(path)")
        }
        arguments.add("-drive", contents)
    }

    /// The type of drive, and where it's connected
    private func opticalDevice(place: Int) -> String {
        switch architecture {
        case .arm:
            return "usb-storage"
        case .m68k:
            return place == 0 ? "scsi-cd,scsi-id=3" : "scsi-cd"     // 3: where Macs had it
        case .x86 where config.machineType == nil:
            return "ide-cd,bus=ide.\(place)"        // one drive per connector
        case .x86, .powerPC:
            return place == 0 ? "ide-cd,bus=ide.0" : "ide-cd"
        }
    }
}
