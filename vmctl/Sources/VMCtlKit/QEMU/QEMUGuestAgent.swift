import Foundation

// What the guest itself says about its network, through the QEMU guest agent:
// a program that can be installed in the guest (qemu-guest-agent on Linux, part
// of the virtio guest tools on Windows).

extension QEMUVM {
    /// The IP addresses of the running VM, by MAC address as in macAddress(of:)
    public func ipAddresses() -> [String: String] {
        let networks = (config.networks ?? []).filter { $0.mode != "none" }.map { network in
            GuestNetwork(mac: macAddress(of: network),
                         subnet: network.mode == "shared" ? network.subnet.flatMap { try? IPv4Subnet($0) } : nil)
        }
        return VMCtl.ipAddresses(of: networks, askGuest: ipAddressesFromGuest)
    }

    private func ipAddressesFromGuest() throws -> [String: String] {
        guard try guestAgentRuns() else { return [:] }
        return try QEMUGuestAgent(socket: path("guest-agent.sock")).ipAddresses()
    }

    /// QEMU knows whether a program in the guest has opened the channel. Without
    /// one we'd wait for an answer that never comes.
    private func guestAgentRuns() throws -> Bool {
        let devices = try QMPClient(socket: path("qmp.sock"), timeout: 2).run("query-chardev") as? [[String: Any]]
        let channel = devices?.first { $0["label"] as? String == "qga0" }
        return channel?["frontend-open"] as? Bool ?? false
    }
}

/// A guest's place in a network, to find its IP address
struct GuestNetwork {
    let mac: String
    /// Shared networks: the one it's in. The Mac may remember an address that
    /// the guest had in another network before.
    let subnet: IPv4Subnet?

    func canHave(_ address: String) -> Bool { subnet?.contains(address) ?? true }
}

extension VMCtl {
    /// The IP addresses that guests have on networks, by MAC address
    /// - askGuest: for those the Mac doesn't know, on bridged networks above all
    static func ipAddresses(of networks: [GuestNetwork], askGuest: () throws -> [String: String]) -> [String: String] {
        var found: [String: String] = [:]
        #if os(macOS)
        for network in networks { found[network.mac] = lookupIP(of: network) }
        #endif
        let missing = networks.map(\.mac).filter { found[$0] == nil }
        if !missing.isEmpty, let told = try? askGuest() {
            for mac in missing { found[mac] = told[MACAddress.normalized(mac)] }
        }
        return found
    }
}

/// Talks to the agent: JSON lines as with QEMU itself, but it doesn't say hello,
/// and answers to an earlier client may still be in the channel.
final class QEMUGuestAgent {
    private let connection: LineConnection

    init(socket path: String) throws {
        guard let handle = try UnixSocket.connect(to: path, timeout: 2) else { throw QMPClient.Failure.noAnswer }
        connection = LineConnection(handle)
        let number = Int.random(in: 1...1_000_000)
        try connection.send(["execute": "guest-sync", "arguments": ["id": number]])
        while try connection.receive()["return"] as? Int != number {}
    }

    func ipAddresses() throws -> [String: String] {
        Self.ipAddresses(in: try run("guest-network-get-interfaces"))
    }

    private func run(_ command: String) throws -> Any {
        try connection.send(["execute": command])
        let reply = try connection.receive()
        guard let result = reply["return"] else {
            let error = reply["error"] as? [String: Any]
            throw QMPClient.Failure.refused(error?["desc"] as? String ?? "the guest agent refused \(command)")
        }
        return result
    }

    /// The first address of each interface that others can reach, IPv4 if it
    /// has one, by MAC address
    static func ipAddresses(in reply: Any) -> [String: String] {
        var addresses: [String: String] = [:]
        for interface in reply as? [[String: Any]] ?? [] {
            guard let mac = interface["hardware-address"] as? String else { continue }
            let all = (interface["ip-addresses"] as? [[String: Any]] ?? [])
                .compactMap { $0["ip-address"] as? String }
                .filter { !$0.hasPrefix("127.") && !$0.hasPrefix("169.254.") && $0 != "::1" && !$0.lowercased().hasPrefix("fe80") }
            guard let address = all.first(where: { !$0.contains(":") }) ?? all.first else { continue }
            // A bridge in the guest has its interface's MAC address, and the
            // IP address: the interface itself has none then
            addresses[MACAddress.normalized(mac)] = addresses[MACAddress.normalized(mac)] ?? address
        }
        return addresses
    }
}
