import Foundation
import XCTest
@testable import VMCtlKit

/// The networks that vmctl makes on Linux, without setting any up
final class HostNetworkTests: XCTestCase {
    private var directory: String!
    private var networks: HostNetworkList!

    override func setUpWithError() throws {
        directory = "/tmp/vmctl-\(UUID().uuidString.prefix(8))"
        networks = HostNetworkList(directory: directory)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: directory)
    }

    private func network(_ name: String, bridge: String = "br0", subnet: String = "10.0.40.0/24",
                         gateway: String? = nil) throws -> HostNetwork {
        try HostNetwork(name: name, bridge: bridge, subnet: subnet, gateway: gateway, nat: true, dhcp: true)
    }

    func testSettingsAreChecked() throws {
        XCTAssertEqual(try network("lab").gateway, "10.0.40.1")
        XCTAssertEqual(try network("lab", gateway: "10.0.40.254").gateway, "10.0.40.254")
        XCTAssertThrowsError(try network("Lab"))
        XCTAssertThrowsError(try network("lab", bridge: "a-name-that-is-too-long"))
        XCTAssertThrowsError(try network("lab", subnet: "10.0.40.7/24"))
        XCTAssertThrowsError(try network("lab", subnet: "0.0.0.0/4"))
        XCTAssertThrowsError(try network("lab", gateway: "10.0.41.1"))
        XCTAssertThrowsError(try network("lab", gateway: "nonsense"))
    }

    func testSaving() throws {
        XCTAssertEqual(try networks.all(), [])
        let lab = try network("lab")
        try networks.checkIsFree(lab)
        try networks.save(lab)
        XCTAssertEqual(try networks.find("lab"), lab)

        XCTAssertThrowsError(try networks.checkIsFree(network("lab", bridge: "br1", subnet: "10.9.0.0/24")))
        XCTAssertThrowsError(try networks.checkIsFree(network("other", bridge: "br0", subnet: "10.9.0.0/24")))
        XCTAssertThrowsError(try networks.checkIsFree(network("other", bridge: "br1", subnet: "10.0.0.0/16")))
        XCTAssertNoThrow(try networks.checkIsFree(network("other", bridge: "br1", subnet: "10.0.41.0/24")))

        try networks.remove(lab)
        XCTAssertThrowsError(try networks.find("lab"))
    }

    /// As qemu-netctl wrote it
    func testFileOfQemuNetctl() throws {
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try """
            name: auto-1c2b
            bridge: qemu-1c2b
            subnet: 10.40.0.0/16
            gateway: 10.40.0.1
            nat: true
            dhcp: true

            """.write(toFile: directory + "/auto-1c2b.yml", atomically: true, encoding: .utf8)
        XCTAssertEqual(try networks.find("auto-1c2b").bridge, "qemu-1c2b")
    }

    func testNewNetworkForASubnet() throws {
        let first = try networks.newNetwork(forSubnet: "10.40.0.0/16") { _ in false }
        XCTAssertEqual(first, try networks.newNetwork(forSubnet: "10.40.0.0/16") { _ in false })
        XCTAssertTrue(first.nat && first.dhcp)
        let second = try networks.newNetwork(forSubnet: "10.40.0.0/16") { $0 == first.bridge }
        XCTAssertNotEqual(first.bridge, second.bridge)
    }

    func testDHCPRange() throws {
        func range(_ subnet: String) throws -> String? {
            try HostNetworkSetup.dhcpArguments(for: network("lab", subnet: subnet))
                .first { $0.hasPrefix("--dhcp-range=") }
        }
        XCTAssertEqual(try range("10.0.40.0/24"), "--dhcp-range=10.0.40.64,10.0.40.254,255.255.255.0,12h")
        XCTAssertEqual(try range("10.0.40.0/30"), "--dhcp-range=10.0.40.2,10.0.40.2,255.255.255.252,12h")
    }

    /// Other lines in QEMU's file stay.
    func testPermissions() throws {
        let lab = try network("lab"), other = try network("lab-2", bridge: "br1")
        let mine = "allow virbr0"
        let one = HostNetworkSetup.permissions(mine, with: lab)
        XCTAssertEqual(one, "allow virbr0\n# BEGIN qemu-netctl: lab\nallow br0\n# END qemu-netctl: lab\n")
        let two = HostNetworkSetup.permissions(one, with: other)
        XCTAssertEqual(HostNetworkSetup.permissions(two, without: other), one)
        XCTAssertEqual(HostNetworkSetup.permissions(one, without: lab), mine + "\n")
    }
}
