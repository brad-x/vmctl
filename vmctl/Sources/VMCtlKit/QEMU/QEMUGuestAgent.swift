import Foundation

// What the guest itself says about its network, through the QEMU guest agent:
// a program that can be installed in the guest (qemu-guest-agent on Linux, part
// of the virtio guest tools on Windows).

extension QEMUVM {
    /// The IP addresses of the running VM, by MAC address as in macAddress(of:)
    public func ipAddresses() -> [String: String] {
        let macs = (config.networks ?? []).filter { $0.mode != "none" }.map(macAddress)
        var found: [String: String] = [:]
        #if os(macOS)
        for mac in macs { found[mac] = VMCtl.lookupIP(forMAC: mac) }
        #endif
        // The Mac may not know: a guest on a bridged network, for example
        let missing = macs.filter { found[$0] == nil }
        if !missing.isEmpty, let told = try? ipAddressesFromGuest() {
            for mac in missing { found[mac] = told[MACAddress.normalized(mac)] }
        }
        return found
    }

    private func ipAddressesFromGuest() throws -> [String: String] {
        guard try guestAgentRuns() else { return [:] }
        let agent = try QEMUGuestAgent(socket: path("guest-agent.sock"))
        return QEMUGuestAgent.ipAddresses(in: try agent.run("guest-network-get-interfaces"))
    }

    /// QEMU knows whether a program in the guest has opened the channel. Without
    /// one we'd wait for an answer that never comes.
    private func guestAgentRuns() throws -> Bool {
        let devices = try QMPClient(socket: path("qmp.sock"), timeout: 2).run("query-chardev") as? [[String: Any]]
        let channel = devices?.first { $0["label"] as? String == "qga0" }
        return channel?["frontend-open"] as? Bool ?? false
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

    func run(_ command: String) throws -> Any {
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
