#if os(macOS)
import XCTest
@testable import VMCtlKit

/// Fedora CoreOS as the system of a Docker host
final class DockerSystemTests: XCTestCase {
    func testFindsTheImageInFedorasList() throws {
        let list = Data("""
            {"stream": "stable", "architectures": {
              "aarch64": {"artifacts": {"applehv": {"release": "45.1.2.3", "formats": {"raw.gz": {"disk": {
                "location": "https://example.org/arm.raw.gz", "signature": "https://example.org/arm.sig", "sha256": "abc"}}}}}},
              "x86_64": {"artifacts": {"qemu": {"release": "45.1.2.3", "formats": {}}}}}}
            """.utf8)
        let image = try CoreOSImage(list: list, architecture: "aarch64")
        XCTAssertEqual(image.release, "45.1.2.3")
        XCTAssertEqual(image.location, "https://example.org/arm.raw.gz")
        XCTAssertEqual(image.sha256, "abc")
        XCTAssertThrowsError(try CoreOSImage(list: list, architecture: "x86_64"), "none for Apple's hypervisor")
    }

    private func setup(home: String?, rosetta: Bool = false) throws -> (json: [String: Any], script: String) {
        let data = try DockerSetup(hostName: "docker", homeFolder: home, hasRosetta: rosetta).ignition()
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let files = try XCTUnwrap((json["storage"] as? [String: Any])?["files"] as? [[String: Any]])
        let folders = try XCTUnwrap(files.first { $0["path"] as? String == "/etc/vmctl/folders.sh" })
        let source = try XCTUnwrap((folders["contents"] as? [String: Any])?["source"] as? String)
        let script = try XCTUnwrap(Data(base64Encoded: String(source.dropFirst("data:;base64,".count))))
        return (json, String(decoding: script, as: UTF8.self))
    }

    func testDataDiskIsNeverWiped() throws {
        let storage = try XCTUnwrap(try setup(home: nil).json["storage"] as? [String: Any])
        let disks = try XCTUnwrap(storage["filesystems"] as? [[String: Any]])
        XCTAssertEqual(disks.map { $0["wipeFilesystem"] as? Bool }, [false])
    }

    func testFolders() throws {
        XCTAssertFalse(try setup(home: nil).script.contains("mount"))
        XCTAssertTrue(try setup(home: "/Users/it's me").script.contains(#"home='/Users/it'\''s me'"#))
        XCTAssertTrue(try setup(home: nil, rosetta: true).script.contains("binfmt_misc/register"))
    }

    /// The system is made again when the setup differs, so it has to come out
    /// the same for the same settings.
    func testSetupIsStable() throws {
        let setup = DockerSetup(hostName: "docker", homeFolder: "/Users/me", hasRosetta: true)
        XCTAssertEqual(try setup.ignition(), try setup.ignition())
        XCTAssertNotEqual(try setup.ignition(),
                          try DockerSetup(hostName: "docker", homeFolder: nil, hasRosetta: true).ignition())
    }

    /// Hosts made by vmctl 0.4 and older
    func testReadsOldSettings() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("vm.yaml")
        try """
            vm: {name: Docker, cpus: 4, memory_mb: 4096, disk: data.img, efi_store: '', os: docker}
            networks: []
            docker: {alpine: 3.25.1, branch: v3.25, share_home: true, idle_minutes: 5}
            """.write(to: file, atomically: true, encoding: .utf8)
        var cfg = try VMCtl().loadConfig(file)
        XCTAssertEqual(cfg.docker?.alpine, "3.25.1")
        XCTAssertEqual(cfg.docker?.idleMinutes, 5)
        cfg.docker?.alpine = nil
        cfg.docker?.branch = nil
        try VMCtl().saveConfig(cfg, to: file)
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("alpine"))
    }
}
#endif
