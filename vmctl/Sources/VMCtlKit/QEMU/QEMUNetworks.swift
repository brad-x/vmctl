import Foundation

/// A vmnet-helper process: it connects a VM to one of macOS's networks, so
/// that QEMU doesn't have to run as root. The two talk over a pair of sockets.
public struct QEMUNetworkHelper: Equatable {
    /// The helper's socket
    public var socket: String
    /// QEMU's socket
    public var clientSocket: String
    /// What kind of network it is, in vmnet-helper's options
    public var options: [String]
}

extension QEMUCommandBuilder {
    mutating func addNetworks() throws {
        if let mode = config.oldNetworkMode, mode != "none", config.networks == nil {
            warnings.append("NETWORK_MODE in vm.yml isn't supported any more, so the VM has no "
                + "network: use NETWORKS")
        }
        let networks = config.networks ?? []
        if host.isMac && host.vmnetHelper == nil && networks.contains(where: { $0.mode != "none" }) {
            warnings.append("vmnet-helper not found: networks only work when run as root")
        }
        try architecture.checkNumber(of: networks)
        for (number, network) in networks.enumerated() where network.mode != "none" {
            let connection = host.isMac
                ? try macConnection(network, number: number)
                : try linuxConnection(network, number: number)
            arguments.add("-netdev", connection)
            addNetworkDevice(number: number, mac: network.mac)
        }
    }

    private mutating func addNetworkDevice(number: Int, mac: String) {
        let device: String
        switch architecture {
        case .x86: device = config.machineType == nil ? "virtio-net-pci" : "ne2k_pci"
        case .arm: device = "virtio-net-pci"
        case .powerPC: device = "sungem"
        case .m68k:
            // A chip on the Quadra's board. It's there already, and only has
            // to be connected.
            let address = architecture.macAddressInGuest(for: mac)
            arguments.add("-net", "nic,netdev=net\(number),model=dp83932,macaddr=\(address)")
            return
        }
        arguments.addDevice("\(device),netdev=net\(number),mac=\(mac)")
    }

    // MARK: macOS

    private mutating func macConnection(_ network: QEMUNetwork, number: Int) throws -> String {
        // The same settings, once in vmnet-helper's options and once in QEMU's
        let helperOptions: [String]
        let qemuOptions: String
        switch network.mode {
        case "shared":
            let subnet = try IPv4Subnet(network.subnet ?? "")
            helperOptions = ["--operation-mode", "shared",
                             "--start-address", subnet.firstAddress,
                             "--end-address", subnet.lastAddress,
                             "--subnet-mask", subnet.mask]
            qemuOptions = "start-address=\(subnet.firstAddress),end-address=\(subnet.lastAddress)"
                + ",subnet-mask=\(subnet.mask)"
        case "bridged":
            let interface = try bridgeName(of: network)
            helperOptions = ["--operation-mode", "bridged", "--shared-interface", interface]
            qemuOptions = "ifname=\(interface)"
        default:
            throw unknownMode(network)
        }

        guard host.vmnetHelper != nil else {
            return "vmnet-\(network.mode),id=net\(number),\(qemuOptions)"
        }
        let helper = QEMUNetworkHelper(socket: path("vmnet-\(number).sock"),
                                       clientSocket: path("vmnet-\(number)-client.sock"),
                                       options: helperOptions)
        networkHelpers.append(helper)
        return "dgram,id=net\(number)"
            + ",local.type=unix,local.path=\(helper.clientSocket.asQEMUValue)"
            + ",remote.type=unix,remote.path=\(helper.socket.asQEMUValue)"
    }

    // MARK: Linux

    private mutating func linuxConnection(_ network: QEMUNetwork, number: Int) throws -> String {
        switch network.mode {
        case "shared":
            let subnet = try IPv4Subnet(network.subnet ?? "")
            if let bridge = host.bridge(forSubnet: subnet.text) {
                return "bridge,id=net\(number),br=\(bridge)"
            }
            warnings.append("there is no shared network on \(subnet.text), so net\(number) has one of its "
                + "own, where other VMs can't reach it: see sudo vmctl network ensure --subnet \(subnet.text)")
            return "user,id=net\(number),net=\(subnet.text),dhcpstart=\(subnet.firstAddress)"
        case "bridged":
            return "bridge,id=net\(number),br=\(try bridgeName(of: network))"
        default:
            throw unknownMode(network)
        }
    }

    // MARK: Checks

    private func bridgeName(of network: QEMUNetwork) throws -> String {
        guard let bridge = network.bridge else {
            throw VMCtlError.configError("\(config.name): a bridged network needs BRIDGE")
        }
        return bridge
    }

    private func unknownMode(_ network: QEMUNetwork) -> VMCtlError {
        .configError("\(config.name): unknown network mode \(network.mode)")
    }
}

/// A subnet such as 10.40.0.0/16.
struct IPv4Subnet {
    let text: String
    let prefixLength: Int
    private let network: UInt32
    private let maskBits: UInt32

    init(_ text: String) throws {
        let parts = text.split(separator: "/")
        // At most /30: a smaller one has no room for a VM and its router
        guard parts.count == 2, let length = Int(parts[1]), (1...30).contains(length),
              let address = Self.number(from: parts[0]) else {
            throw VMCtlError.configError("\"\(text)\" isn't a subnet such as 10.40.0.0/16")
        }
        self.text = text
        prefixLength = length
        maskBits = UInt32.max << (32 - length)
        network = address & maskBits
        guard network == address else {
            throw VMCtlError.configError("\(text) isn't the start of a subnet: "
                + "did you mean \(Self.text(from: network))/\(length)?")
        }
    }

    /// The subnet that an address is in, with a mask such as 255.255.255.0
    init(containing address: String, mask: String) throws {
        guard let number = Self.number(from: address[...]), let maskBits = Self.number(from: mask[...]) else {
            throw VMCtlError.configError("\(address) and \(mask) aren't an address and a mask")
        }
        try self.init("\(Self.text(from: number & maskBits))/\(maskBits.nonzeroBitCount)")
    }

    /// How many addresses computers can have
    var numberOfAddresses: Int { Int(~maskBits) - 1 }

    /// One of those addresses, counted from 0
    func address(_ number: Int) -> String { Self.text(from: network + 1 + UInt32(number)) }

    func contains(_ address: String) -> Bool {
        Self.number(from: address[...]).map { $0 & maskBits == network } ?? false
    }

    func overlaps(_ other: IPv4Subnet) -> Bool {
        let sharedBits = maskBits & other.maskBits
        return network & sharedBits == other.network & sharedBits
    }

    var mask: String { Self.text(from: maskBits) }
    // The very first address is the subnet's own, the very last its broadcast
    var firstAddress: String { Self.text(from: network + 1) }
    var lastAddress: String { Self.text(from: (network | ~maskBits) - 1) }

    private static func number(from text: Substring) -> UInt32? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false).map { UInt8($0) }
        guard parts.count == 4 else { return nil }
        var number: UInt32 = 0
        for part in parts {
            guard let part else { return nil }
            number = number * 256 + UInt32(part)
        }
        return number
    }

    private static func text(from number: UInt32) -> String {
        [24, 16, 8, 0].map { String((number >> $0) & 255) }.joined(separator: ".")
    }
}
