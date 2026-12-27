import Foundation
import Yams

// On Linux, VMs with a "shared" network on the same subnet are on a bridge
// that vmctl makes. This does what the qemu-netctl tool did before, and uses
// its files, so that networks made with it go on working.
//
// It's only used on Linux, but builds everywhere: so its tests run on a Mac.

/// A network of this computer that VMs can be on. What's saved is a
/// description: Linux forgets the network itself when it restarts, and vmctl
/// sets it up again for the next VM that needs it.
public struct HostNetwork: Codable, Equatable {
    public var name: String
    /// The name of the network interface that connects the VMs
    public var bridge: String
    public var subnet: String
    /// This computer's address on it
    public var gateway: String
    /// Whether VMs get out to other networks through this computer
    public var nat: Bool
    /// Whether VMs get their addresses from this computer
    public var dhcp: Bool

    /// - gateway: nil for the subnet's first address
    public init(name: String, bridge: String, subnet: String, gateway: String? = nil,
                nat: Bool, dhcp: Bool) throws {
        let range = try IPv4Subnet(subnet)
        guard name.range(of: "^[a-z0-9][a-z0-9-]{0,30}[a-z0-9]$", options: .regularExpression) != nil else {
            throw VMCtlError.configError(
                "\"\(name)\" isn't a network name: 2 to 32 of a-z, 0-9 and -, with no - at either end")
        }
        guard bridge.range(of: "^[a-zA-Z0-9][a-zA-Z0-9_-]{0,14}$", options: .regularExpression) != nil else {
            throw VMCtlError.configError("\"\(bridge)\" isn't a bridge name: up to 15 letters, digits, _ and -")
        }
        guard range.prefixLength >= 8 else {
            throw VMCtlError.configError("\(subnet) is too large: /8 at most")
        }
        if let gateway, !range.contains(gateway) {
            throw VMCtlError.configError("the gateway \(gateway) isn't in \(subnet)")
        }
        self.name = name
        self.bridge = bridge
        self.subnet = subnet
        self.gateway = gateway ?? range.firstAddress
        self.nat = nat
        self.dhcp = dhcp
    }
}

// MARK: - The saved networks

/// Finds and keeps the descriptions, one file for each network.
public struct HostNetworkList {
    private let directory: String

    public init(directory: String = "/etc/qemu-netctl/networks") {
        self.directory = directory
    }

    public func all() throws -> [HostNetwork] {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        return try files.filter { $0.hasSuffix(".yml") && !$0.hasPrefix(".") }.sorted().map { file in
            let text = try String(contentsOfFile: "\(directory)/\(file)", encoding: .utf8)
            return try YAMLDecoder().decode(HostNetwork.self, from: text)
        }
    }

    public func find(_ name: String) throws -> HostNetwork {
        guard let network = try all().first(where: { $0.name == name }) else {
            throw VMCtlError.configError("there is no network \(name)")
        }
        return network
    }

    func save(_ network: HostNetwork) throws {
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try replaceFile("\(directory)/\(network.name).yml", with: YAMLEncoder().encode(network))
    }

    func remove(_ network: HostNetwork) throws {
        try FileManager.default.removeItem(atPath: "\(directory)/\(network.name).yml")
    }

    /// Refuses a new network that gets in the way of another.
    func checkIsFree(_ new: HostNetwork) throws {
        let range = try IPv4Subnet(new.subnet)
        for other in try all() {
            if other.name == new.name {
                throw VMCtlError.configError("there is a network \(new.name) already")
            }
            if other.bridge == new.bridge {
                throw VMCtlError.configError("the network \(other.name) uses the bridge \(new.bridge)")
            }
            if try range.overlaps(IPv4Subnet(other.subnet)) {
                throw VMCtlError.configError(
                    "\(new.subnet) overlaps \(other.subnet), which is the network \(other.name)")
            }
        }
    }

    /// A network for a subnet that a VM asks for, with names of its own
    /// - isTaken: whether this computer has an interface of that name
    func newNetwork(forSubnet subnet: String, isTaken: (_ bridge: String) -> Bool) throws -> HostNetwork {
        let others = try all()
        // The same names for the same subnet, unless something has them
        let numbers = UUID.v5(namespace: .namespaceDNS, name: subnet).uuidString.lowercased()
            .replacingOccurrences(of: "-", with: "")
        for start in stride(from: 0, to: numbers.count, by: 4) {
            let part = String(numbers.dropFirst(start).prefix(4))
            let network = try HostNetwork(name: "auto-\(part)", bridge: "qemu-\(part)", subnet: subnet,
                                          nat: true, dhcp: true)
            let isUsed = others.contains { $0.name == network.name || $0.bridge == network.bridge }
            if !isUsed && !isTaken(network.bridge) { return network }
        }
        throw VMCtlError.configError("found no free name for a network on \(subnet)")
    }
}
