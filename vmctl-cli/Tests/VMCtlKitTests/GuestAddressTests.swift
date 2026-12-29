import XCTest
@testable import VMCtlKit

/// Finding the IP address a guest got
final class GuestAddressTests: XCTestCase {
    func testMACAddressesAreComparedInOneForm() {
        XCTAssertEqual(MACAddress.normalized("52:54:0:AB:c:56"), "52:54:00:ab:0c:56")
    }

    func testAnswerOfTheGuestAgent() throws {
        let reply = try JSONSerialization.jsonObject(with: Data("""
            [{"name": "lo", "hardware-address": "00:00:00:00:00:00",
              "ip-addresses": [{"ip-address": "127.0.0.1"}, {"ip-address": "::1"}]},
             {"name": "eth0", "hardware-address": "52:54:00:AB:00:01",
              "ip-addresses": [{"ip-address": "fe80::1"}, {"ip-address": "fd00::5"}, {"ip-address": "10.0.4.7"}]},
             {"name": "eth1", "hardware-address": "52:54:00:ab:00:02",
              "ip-addresses": [{"ip-address": "169.254.3.4"}, {"ip-address": "fd00::6"}]},
             {"name": "eth2", "hardware-address": "52:54:00:ab:00:03"}]
            """.utf8))
        XCTAssertEqual(QEMUGuestAgent.ipAddresses(in: reply),
                       ["52:54:00:ab:00:01": "10.0.4.7", "52:54:00:ab:00:02": "fd00::6"])
    }

    /// After a change from a bridged to a shared network, the Mac still knows the old address
    func testAddressesOfOtherNetworksDoNotCount() throws {
        let shared = GuestNetwork(mac: "", subnet: try IPv4Subnet("10.77.0.0/24"))
        XCTAssertEqual(["192.168.0.123", "10.77.0.3"].first(where: shared.canHave), "10.77.0.3")
        XCTAssertTrue(GuestNetwork(mac: "", subnet: nil).canHave("192.168.0.123"))
        let network = NetworkConfig(name: "eth0", mode: "shared", start_address: "10.0.4.10", end_address: "10.0.4.200",
                                    subnet_mask: "255.255.255.0")
        XCTAssertEqual(network.sharedSubnet?.text, "10.0.4.0/24")
        XCTAssertNil(NetworkConfig(name: "eth0", mode: "bridged", interface: "en0").sharedSubnet)
    }

    #if os(macOS)
    func testLeases() {
        let leases = """
            {
            \tname=glstack
            \tip_address=10.77.0.2
            \thw_address=ff,da:be:53:a3:0:2:0:0:ab:11:cf:af
            }
            {
            \tname=brew-test
            \tip_address=10.0.4.13
            \thw_address=1,2:bd:4f:7c:d8:71
            }
            """
        XCTAssertEqual(VMCtl.ipAddresses(of: "02:bd:4f:7c:d8:71", inLeases: leases), ["10.0.4.13"])
        XCTAssertEqual(VMCtl.ipAddresses(of: "52:54:00:12:34:56", inLeases: leases), [])
    }

    func testNeighborTable() {
        func entry(ip: [UInt8], interface: String, mac: [UInt8]) -> [UInt8] {
            let header = [UInt8](repeating: 0, count: MemoryLayout<rt_msghdr>.size)
            let address: [UInt8] = [16, 2, 0, 0] + ip + [UInt8](repeating: 0, count: 8)
            let link: [UInt8] = [20, 18, 0, 0, 6, UInt8(interface.utf8.count), UInt8(mac.count), 0]
                + Array(interface.utf8) + mac
            var all = header + address + link + [UInt8](repeating: 0, count: max(0, 20 - link.count))
            all[0] = UInt8(all.count)
            return all
        }
        let table = entry(ip: [10, 0, 4, 9], interface: "", mac: [])         // no answer
            + entry(ip: [10, 77, 0, 2], interface: "", mac: [0x52, 0x54, 0, 0x12, 0x34, 0x56])
            + entry(ip: [192, 168, 0, 5], interface: "en0", mac: [2, 0, 0, 0, 0, 1])
        let expected = ["52:54:00:12:34:56": ["10.77.0.2"], "02:00:00:00:00:01": ["192.168.0.5"]]
        XCTAssertEqual(NeighborTable.parse(table), expected)
        // Half an entry at the end, if it changed while it was read
        XCTAssertEqual(NeighborTable.parse(table + table.prefix(50)), expected)
    }
    #endif
}
