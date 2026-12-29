import Foundation
import XCTest
@testable import VMCtlKit

/// Changing the settings of stopped QEMU VMs
final class QEMUSettingsTests: XCTestCase {
    private var home: URL!

    override func setUpWithError() throws {
        home = URL(fileURLWithPath: "/tmp/vmctl-\(UUID().uuidString.prefix(8))")
        setenv("VMCTL_HOME", home.path, 1)
        try addVM("""
            VM:
              UUID: 1234
              NAME: test
              CPU_TOPOLOGY: '4'
              SOMETHING_NEW:
                A:
                - 1
                - 'x'
              NETWORKS:
              - {MODE: shared, SUBNET: 10.0.2.0/24, MAC: '52:54:00:12:34:56'}

            """)
        for disc in ["a.iso", "a, b: #c's.iso"] {
            FileManager.default.createFile(atPath: self.disc(disc), contents: Data("disc".utf8))
        }
    }

    override func tearDownWithError() throws {
        unsetenv("VMCTL_HOME")
        try? FileManager.default.removeItem(at: home)
    }

    private var file: URL { home.appendingPathComponent("test/vm.yml") }

    private func addVM(_ text: String, file name: String = "vm.yml") throws {
        let directory = home.appendingPathComponent("test")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try text.write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    private func disc(_ name: String) -> String { home.appendingPathComponent(name).path }

    /// Read again each time, as a new command would
    private var vm: QEMUVM {
        get throws { try XCTUnwrap(try VMCtl().findQEMUVM("test")) }
    }

    private var drives: [OpticalDrive] {
        get throws { try vm.config.opticalDrives }
    }

    func testDiscs() throws {
        let odd = disc("a, b: #c's.iso")
        XCTAssertEqual(try vm.insertDisc(odd, drive: nil, newDrive: false, boot: nil).drive, 0)
        XCTAssertEqual(try vm.insertDisc(disc("a.iso"), drive: nil, newDrive: true, boot: true).drive, 1)
        XCTAssertEqual(try drives, [OpticalDrive(drive: 0, path: odd, boot: false),
                                    OpticalDrive(drive: 1, path: disc("a.iso"), boot: true)])

        try vm.setBootDrive(0)
        XCTAssertEqual(try drives.map(\.boot), [true, false])
        try vm.setBootDrive(nil)
        XCTAssertEqual(try drives.map(\.boot), [false, false])

        XCTAssertThrowsError(try vm.ejectDisc(drive: nil), "two drives have a disc")
        XCTAssertEqual(try vm.ejectDisc(drive: 0).drive, 0)
        XCTAssertThrowsError(try vm.setBootDrive(0), "it's empty")
        XCTAssertEqual(try vm.insertDisc(disc("a.iso"), drive: nil, newDrive: false, boot: nil).drive, 0)

        XCTAssertThrowsError(try vm.removeDrive(nil), "there are two")
        XCTAssertEqual(try vm.removeDrive(1), 1)
        XCTAssertEqual(try vm.removeDrive(nil), 0)
        XCTAssertEqual(try drives, [])
        XCTAssertThrowsError(try vm.ejectDisc(drive: nil), "it has no drives")
    }

    func testImpossibleDiscs() throws {
        let before = try String(contentsOf: file, encoding: .utf8)
        XCTAssertThrowsError(try vm.insertDisc(disc("missing.iso"), drive: nil, newDrive: false, boot: nil))
        XCTAssertThrowsError(try vm.insertDisc(disc("a.iso"), drive: 3, newDrive: false, boot: nil))
        XCTAssertThrowsError(try vm.insertDisc(nil, drive: nil, newDrive: false, boot: nil))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), before)

        for _ in 1..<VMConfig.maxOpticalDrives {
            _ = try vm.insertDisc(nil, drive: nil, newDrive: true, boot: nil)
        }
        XCTAssertThrowsError(try vm.insertDisc(nil, drive: nil, newDrive: true, boot: nil), "one too many")

        try addVM("VM:\n  UUID: 1\n  ARCHITECTURE: m68k\n")
        XCTAssertThrowsError(try vm.insertDisc(disc("a.iso"), drive: nil, newDrive: false, boot: true))
        XCTAssertThrowsError(try vm.setBootDrive(0))
    }

    /// Settings that vmctl doesn't know, and how values are written, stay.
    func testOtherSettingsStay() throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        _ = try vm.insertDisc(disc("a.iso"), drive: nil, newDrive: false, boot: nil)
        let text = try String(contentsOf: file, encoding: .utf8)
        for kept in ["CPU_TOPOLOGY: '4'", "SOMETHING_NEW:\n    A:\n    - 1\n    - 'x'\n", "'52:54:00:12:34:56'"] {
            XCTAssertTrue(text.contains(kept), "\(kept) in:\n\(text)")
        }
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions]
        XCTAssertEqual(permissions as? Int, 0o600)
    }

    /// The first versions called the file <VM's name>.yml.
    func testOldFileName() throws {
        try FileManager.default.removeItem(at: file)
        try addVM("VM:\n  UUID: 1234\n", file: "test.yml")
        _ = try vm.insertDisc(disc("a.iso"), drive: nil, newDrive: false, boot: nil)
        XCTAssertEqual(try drives.first?.path, disc("a.iso"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("test/test.yml").path))
    }

    // MARK: Creating and changing

    /// Settings for a VM without disks, so that no qemu-img is needed
    private func settings(_ architecture: QEMUArchitecture) -> QEMUSettings {
        var settings = QEMUSettings()
        settings.architecture = architecture
        settings.memorySize = "2G"
        settings.cpuTopology = "2"
        return settings
    }

    private func create(_ name: String, _ settings: QEMUSettings) throws -> QEMUVM {
        try VMCtl().createQEMUVM(name, settings) { _ in }
    }

    func testCreateAndChange() throws {
        var new = settings(.powerPC)
        new.networks = try QEMUNetwork.list(from: ["mode=shared,subnet=10.40.0.0/24"])
        new.gpu = "A GPU"
        new.usbTablet = true
        let created = try create("Macs/Old/G4", new)
        XCTAssertEqual(created.config.memorySize, "2G")
        XCTAssertEqual(created.config.cpuCount, 2)
        XCTAssertNotNil(UUID(uuidString: created.config.uuid))
        XCTAssertNotNil(created.config.vncDisplay.flatMap { Int($0) })
        XCTAssertThrowsError(try create("Macs/Old/G4", new), "it exists")
        XCTAssertThrowsError(try create("Macs/Old/G4/inside", new), "it's inside a VM")

        // The same network keeps its MAC address, and a new one gets another
        var changes = QEMUSettings()
        changes.networks = try QEMUNetwork.list(
            from: ["mode=bridged,bridge=en0,mac=52:54:00:00:00:01", "mode=shared,subnet=10.40.0.0/24",
                   "mode=shared,subnet=10.40.0.0/24"],
            existing: created.config.networks ?? [])
        changes.gpu = ""
        changes.opticalDrives = [OpticalDriveConfig(path: disc("a.iso"), boot: true), OpticalDriveConfig()]
        try created.change(changes) { _ in }

        let config = try VMCtl().loadQEMUConfig("Macs/Old/G4")
        let macs = config.networks?.map(\.mac) ?? []
        XCTAssertEqual(macs.first, "52:54:00:00:00:01")
        XCTAssertEqual(macs[1], created.config.networks?.first?.mac)
        XCTAssertEqual(Set(macs).count, 3)
        XCTAssertNil(config.gpu, "an empty text removes it")
        XCTAssertEqual(config.usbTablet, true, "what isn't given stays")
        XCTAssertEqual(config.opticalDrives.map(\.boot), [true, false])
        XCTAssertEqual(config.uuid, created.config.uuid)
    }

    func testDisks() throws {
        var settings = settings(.powerPC)
        settings.disks = [QEMUDisk(name: "root")]
        XCTAssertThrowsError(try create("a", settings), "a new disk needs a size")
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("a").path),
                       "nothing is left of it")

        // A disk that is there already is used as it is
        let directory = home.appendingPathComponent("a")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try "disk".write(to: directory.appendingPathComponent("root"), atomically: true, encoding: .utf8)
        let vm = try create("a", settings)
        XCTAssertEqual(vm.config.disks, ["root"])

        settings.disks = []
        try vm.change(settings) { _ in }
        XCTAssertEqual(try VMCtl().loadQEMUConfig("a").disks, [])
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("root"), encoding: .utf8), "disk")
    }

    func testImpossibleSettings() throws {
        func check(_ reason: String, _ change: (inout QEMUSettings) throws -> Void) {
            var settings = settings(.powerPC)
            XCTAssertThrowsError(try { try change(&settings); _ = try create("bad", settings) }(), reason)
        }
        check("memory") { $0.memorySize = "lots" }
        check("firmware") { $0.firmwareType = "coreboot" }
        check("no program") { $0.program = "/nowhere/qemu-system-ppc" }
        check("not a full path") { $0.program = "qemu-system-ppc" }
        check("not QEMU") { $0.program = "/usr/bin/true" }
        check("clock") { $0.clock = "UTC+1" }
        check("USB") { $0.usbVersion = "4" }
        check("subnet") { $0.networks = try QEMUNetwork.list(from: ["mode=shared,subnet=10.0.0.5/24"]) }
        check("no bridge") { $0.networks = try QEMUNetwork.list(from: ["mode=bridged"]) }
        check("mode") { $0.networks = try QEMUNetwork.list(from: ["mode=magic"]) }
        check("typing mistake") { $0.networks = try QEMUNetwork.list(from: ["mode=shared,sbunet=10.0.0.0/24"]) }
        check("no folder") { $0.shares = try QEMUShare.list(from: ["tag=a,path=/nowhere"]) }
        check("tag") { $0.shares = try QEMUShare.list(from: ["tag=a b,path=/tmp"]) }
        check("same tags") { $0.shares = try QEMUShare.list(from: ["tag=a,path=/tmp", "tag=a,path=/usr"]) }
        check("9p has no users") { $0.shares = try QEMUShare.list(from: ["tag=a,path=/tmp,guest_uid=1"]) }
        check("same disks") { $0.disks = [QEMUDisk(name: "a", size: "1G"), QEMUDisk(name: "a", size: "1G")] }
        check("a Quadra has one network") {
            $0.architecture = .m68k
            $0.networks = try QEMUNetwork.list(from: ["mode=bridged,bridge=en0", "mode=bridged,bridge=en1"])
        }
        check("two to boot from") {
            $0.opticalDrives = [OpticalDriveConfig(path: "/a", boot: true), OpticalDriveConfig(path: "/b", boot: true)]
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("bad").path))
        for name in ["", "/a", "a/", "a//b", "../a", ".a", " a", "a/b ", "a\tb"] {
            XCTAssertThrowsError(try create(name, settings(.powerPC)), name)
        }
    }

    func testDiskSpecs() throws {
        XCTAssertEqual(try QEMUDisk(spec: "root"), QEMUDisk(name: "root"))
        XCTAssertEqual(try QEMUDisk(spec: "root:64G"), QEMUDisk(name: "root", size: "64G"))
        XCTAssertEqual(try QEMUDisk(spec: "name=a:b,size=1G"), QEMUDisk(name: "a:b", size: "1G"))
        XCTAssertThrowsError(try QEMUDisk(spec: "size=1G"))
    }

    /// qemuctl wrote the name down too, which would be wrong after moving.
    func testMovingRemovesNAME() throws {
        try vm.move(to: "test2")
        let text = try String(contentsOf: home.appendingPathComponent("test2/vm.yml"), encoding: .utf8)
        XCTAssertFalse(text.contains("NAME"), text)
        XCTAssertTrue(text.contains("SOMETHING_NEW"), text)
    }

    // MARK: Folders and moving

    func testMoving() throws {
        _ = try create("Linux/Gentoo", settings(.powerPC))
        _ = try create("Other", settings(.powerPC))
        XCTAssertThrowsError(try vm(at: "Linux/Gentoo").move(to: "Other"), "it exists")
        XCTAssertThrowsError(try vm(at: "Linux/Gentoo").move(to: "Other/Gentoo"), "Other is a VM")
        try vm(at: "Linux/Gentoo").move(to: "Old/Linux/gentoo")
        try vm(at: "Old/Linux/gentoo").move(to: "Old/Linux/Gentoo")     // only the case
        XCTAssertEqual(VMCtl.scan().folders, ["Old", "Old/Linux"], "the empty folder is gone")

        XCTAssertThrowsError(try VMCtl.moveFolder("Old", to: "Old/Older"))
        XCTAssertThrowsError(try VMCtl.moveFolder("Other", to: "Another"), "a VM isn't a folder")
        XCTAssertThrowsError(try VMCtl.removeFolder("Old/Linux"), "it isn't empty")
        try VMCtl.moveFolder("Old/Linux", to: "New")
        XCTAssertEqual(try vm(at: "New/Gentoo").config.memorySize, "2G")

        try VMCtl.makeFolder("Empty/Inside")
        XCTAssertThrowsError(try VMCtl.makeFolder("Empty"))
        XCTAssertThrowsError(try VMCtl.makeFolder("Other/Folder"))
        try VMCtl.removeFolder("Empty/Inside")
        XCTAssertEqual(VMCtl.scan().folders, ["Empty", "New"])
    }

    private func vm(at path: String) throws -> QEMUVM {
        try XCTUnwrap(try VMCtl().findQEMUVM(path))
    }

    // MARK: Choices

    func testCPUModels() {
        let help = """
            Available CPUs:
              Haswell               (alias configured by machine type)
              Haswell-v1            Intel Core Processor (Haswell)
              max                   Enables all features
              g4                    PVR 000c0209

            Recognized CPUID flags:
              3dnow
            """
        XCTAssertEqual(QEMUChoices.cpuModels(fromHelp: help).map(\.label),
                       ["Haswell", "max  Enables all features", "g4"])
    }
}
