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
}
