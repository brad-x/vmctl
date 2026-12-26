import Foundation
import XCTest
@testable import VMCtlKit

/// The part of VMCtlKit that every platform builds
final class SharedTests: XCTestCase {
    private var home: URL!

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("vmctl-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        setenv("VMCTL_HOME", home.path, 1)
    }

    override func tearDownWithError() throws {
        unsetenv("VMCTL_HOME")
        try? FileManager.default.removeItem(at: home)
    }

    private func write(_ text: String, to path: String) throws {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    func testSHA1() {
        func hex(_ s: String) -> String { sha1(Array(s.utf8)).map { String(format: "%02x", $0) }.joined() }
        XCTAssertEqual(hex(""), "da39a3ee5e6b4b0d3255bfef95601890afd80709")
        XCTAssertEqual(hex("abc"), "a9993e364706816aba3e25717850c26c9cd0d89d")
        XCTAssertEqual(hex("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
                       "84983e441c3bd26ebaae4aa1f95129e5e54670f1")
        XCTAssertEqual(hex(String(repeating: "a", count: 1000)), "291e9a6c66994949b57ba5e650361e98fc36b1ba")
    }

    /// MAC addresses come from these: they must never change.
    func testUUID5() {
        XCTAssertEqual(UUID.v5(namespace: .namespaceDNS, name: "python.org").uuidString.lowercased(),
                       "886313e1-3b8a-5372-9b90-0c9aee199e5d")
    }

    func testSizes() throws {
        XCTAssertEqual(try VMCtl.parseSizeMiB("4G"), 4096)
        XCTAssertEqual(try VMCtl.parseSizeMiB("1.5g"), 1536)
        XCTAssertEqual(try VMCtl.parseSizeMiB("512"), 512)
        XCTAssertThrowsError(try VMCtl.parseSizeMiB("lots"))
    }

    func testScanFindsVMsAndFolders() throws {
        try write("vm: {}", to: "Debian/vm.yaml")
        try write("vm: {}", to: "Linux/Old/Arch/vm.yaml")
        try write("VM: {}", to: "Linux/Gentoo/vm.yml")      // a QEMU VM: not a folder
        try write("", to: ".hidden/vm.yaml")
        let found = VMCtl.scan()
        XCTAssertEqual(found.vms.map { $0.lastPathComponent }, ["Debian", "Arch"])
        XCTAssertEqual(found.folders, ["Linux", "Linux/Old"])
        XCTAssertEqual(found.vms.map { VMCtl.folder(of: $0) }, ["", "Linux/Old"].map { $0.isEmpty ? nil : $0 })
    }

    func testConfigRoundTrip() throws {
        try write("""
            vm:
              name: Debian 13
              cpus: 2
              memory_mb: 2048
              disk: vfkit.img
              efi_store: efi-variable-store
            networks:
            - name: eth0
              mode: bridged
              interface: en0
            cdroms:
            - path: /tmp/a b,c.iso
              boot: true
            - {}
            """, to: "Debian 13/vm.yaml")
        let ctl = VMCtl()
        let url = try ctl.resolveVMDir("Debian 13").appendingPathComponent("vm.yaml")
        try ctl.saveConfig(try ctl.loadConfig(url), to: url)
        let cfg = try ctl.loadConfig(url)
        XCTAssertEqual(cfg.vm.name, "Debian 13")
        XCTAssertEqual(cfg.networks.first?.interface, "en0")
        XCTAssertEqual(cfg.opticalDrives, [OpticalDriveConfig(path: "/tmp/a b,c.iso", boot: true),
                                           OpticalDriveConfig()])
        XCTAssertTrue(cfg.opticalDriveList[0].missing)
    }

    func testCDROMSpecs() throws {
        try write("", to: "a,b.iso")
        let iso = home.appendingPathComponent("a,b.iso").standardizedFileURL.path
        XCTAssertEqual(try VMCtl.parseCDROM(iso), OpticalDriveConfig(path: iso))
        XCTAssertEqual(try VMCtl.parseCDROM("path=\(iso),boot=on"), OpticalDriveConfig(path: iso, boot: true))
        XCTAssertEqual(try VMCtl.parseCDROM("empty"), OpticalDriveConfig())
        XCTAssertThrowsError(try VMCtl.parseCDROM("/nowhere.iso"))
    }
}
