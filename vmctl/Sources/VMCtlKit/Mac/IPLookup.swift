import Foundation

// Which IP address a VM got, by its MAC address

extension VMCtl {
    /// The IP addresses of a running Virtualization VM, by MAC address
    public static func ipAddresses(of networks: [(name: String, mac: String)], vmDirectory: URL) -> [String: String] {
        let settings = (try? VMCtl().loadConfig(vmDirectory.appendingPathComponent("vm.yaml")))?.networks ?? []
        let guests = networks.map { net in
            GuestNetwork(mac: net.mac, subnet: settings.first { $0.name == net.name }?.sharedSubnet)
        }
        return ipAddresses(of: guests) {
            let socket = vmDirectory.appendingPathComponent(GuestAgentPort.socketFile).path
            guard FileManager.default.fileExists(atPath: socket) else { return [:] }
            return try QEMUGuestAgent(socket: socket).ipAddresses()
        }
    }

    static func lookupIP(of network: GuestNetwork) -> String? {
        let mac = MACAddress.normalized(network.mac)
        let leases = try? String(contentsOfFile: "/var/db/dhcpd_leases", encoding: .utf8)
        // Not all guests are in the leases with their MAC address: Debian
        // gives an identifier of its own instead
        let known = (leases.map { ipAddresses(of: mac, inLeases: $0) } ?? []) + (NeighborTable.current()[mac] ?? [])
        return known.first(where: network.canHave)
    }

    /// The addresses macOS gave to VMs, one block of lines for each
    static func ipAddresses(of mac: String, inLeases text: String) -> [String] {
        var found: [String] = []
        var ip: String?
        for line in text.split(separator: "\n") {
            let line = line.trimmingCharacters(in: .whitespaces)
            if line == "}" {
                ip = nil
            } else if line.hasPrefix("ip_address=") {
                ip = String(line.dropFirst("ip_address=".count))
            } else if line.hasPrefix("hw_address="), let comma = line.firstIndex(of: ","),
                      MACAddress.normalized(String(line[line.index(after: comma)...])) == mac, let ip {
                found.append(ip)
            }
        }
        return found
    }
}

/// The computers this Mac has talked to on its networks, VMs included: what
/// `arp -an` shows.
///
/// It's read from the system directly because on macOS 27 `arp` finds nothing
/// when we run it. We do as long as we have a bundle identifier: the command
/// gets its own from vmctl-cli/Info.plist.
enum NeighborTable {
    /// IP addresses by MAC address. There can be old ones among them.
    static func current() -> [String: [String]] {
        var name = [CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_FLAGS, RTF_LLINFO]
        var size = 0
        guard sysctl(&name, UInt32(name.count), nil, &size, nil, 0) == 0, size > 0 else { return [:] }
        size += size / 4        // it may grow before we read it
        var table = [UInt8](repeating: 0, count: size)
        guard sysctl(&name, UInt32(name.count), &table, &size, nil, 0) == 0 else { return [:] }
        return parse(Array(table.prefix(size)))
    }

    /// Each entry is a message header, then the IP address (a sockaddr_in) and
    /// the MAC address (a sockaddr_dl). Their first byte is their length.
    static func parse(_ table: [UInt8]) -> [String: [String]] {
        var addresses: [String: [String]] = [:]
        var start = 0
        while start + 2 <= table.count {
            // The header starts with the length of the whole entry
            let length = Int(table[start]) | Int(table[start + 1]) << 8
            guard length > 0, start + length <= table.count else { break }
            let entry = Array(table[start..<(start + length)])
            start += length

            let ip = MemoryLayout<rt_msghdr>.size
            guard ip + 8 <= entry.count else { continue }
            let link = ip + (Int(entry[ip]) + 3) / 4 * 4        // lengths are rounded up to 4
            guard link + 8 <= entry.count else { continue }
            // The interface's name comes before the address. An entry without
            // an address is of a computer that didn't answer.
            let mac = link + 8 + Int(entry[link + 5])
            guard entry[link + 6] == 6, mac + 6 <= entry.count else { continue }
            let macText = entry[mac..<(mac + 6)].map { String(format: "%02x", $0) }.joined(separator: ":")
            addresses[macText, default: []].append(entry[(ip + 4)..<(ip + 8)].map(String.init).joined(separator: "."))
        }
        return addresses
    }
}
