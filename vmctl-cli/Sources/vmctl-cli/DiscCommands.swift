import Foundation
import ArgumentParser
import VMCtlKit

// The commands for optical drives, on every platform and for all kinds of VM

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
        if let vm = try VMCtl().findQEMUVM(name) {
            let change = try vm.insertDisc(cdrom, drive: drive, newDrive: newDrive, boot: boot)
            report(drive: change.drive)
            if change.forced { print("The guest was still using the old disc; it was taken out anyway") }
            return
        }
        #if os(macOS)
        let (name, cdrom, drive, newDrive, boot) = (self.name, self.cdrom, self.drive, self.newDrive, self.boot)
        try runOnMain {
            let number = try await VMCtl().insertDisc(name: name, path: cdrom, drive: drive,
                                                      newDrive: newDrive, boot: boot)
            report(drive: number)
        }
        #else
        throw VMCtlError.vmNotFound(name)
        #endif
    }

    private func report(drive number: Int) {
        let disc = cdrom.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "empty"
        print("\(name): \(disc) in optical drive \(number)")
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
        if let vm = try VMCtl().findQEMUVM(name) {
            if remove {
                print("\(name): optical drive \(try vm.removeDrive(drive)) removed")
                return
            }
            let change = try vm.ejectDisc(drive: drive)
            print("\(name): optical drive \(change.drive) is empty")
            if change.forced { print("The guest was still using the disc; it was taken out anyway") }
            return
        }
        #if os(macOS)
        let (name, drive, remove) = (self.name, self.drive, self.remove)
        try runOnMain {
            if remove {
                guard let drive else { throw ValidationError("--remove needs --drive") }
                try await VMCtl().removeDrive(name: name, drive: drive)
                print("\(name): optical drive \(drive) removed")
            } else {
                let number = try await VMCtl().ejectDisc(name: name, drive: drive)
                print("\(name): optical drive \(number) is empty")
            }
        }
        #else
        throw VMCtlError.vmNotFound(name)
        #endif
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

    @Flag(name: .customLong("none"), help: "Boot from the disks as usual")
    var noDisc = false

    func run() throws {
        guard (drive != nil) != noDisc else { throw ValidationError("Give either --drive or --none") }
        let source = drive.map { "the disc in optical drive \($0)" } ?? "its disks"
        if let vm = try VMCtl().findQEMUVM(name) {
            try vm.setBootDrive(drive)
            print("\(name) boots from \(source)" + (vm.isRunning ? " from the next start on" : ""))
            return
        }
        #if os(macOS)
        let (name, drive) = (self.name, self.drive)
        try runOnMain {
            try await VMCtl().setBootDrive(name: name, drive: drive)
            print("\(name) boots from \(source)")
        }
        #else
        throw VMCtlError.vmNotFound(name)
        #endif
    }
}
