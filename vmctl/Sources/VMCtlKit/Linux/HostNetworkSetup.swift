import Foundation

/// Sets the networks up in the running system, which takes root: the bridge
/// and its address, NAT with nftables, and DHCP with a dnsmasq for each.
/// Doing it again changes nothing, and repairs what is missing.
public struct HostNetworkSetup {
    private let networks: HostNetworkList
    /// Called with things the user should know
    private let report: (String) -> Void

    /// Which bridges QEMU may connect VMs of ordinary users to
    private static let permissionsFile = "/etc/qemu/bridge.conf"
    private static let forwardingFile = "/etc/sysctl.d/99-qemu-netctl.conf"
    private static let runDirectory = "/run/qemu-netctl"
    private static let leaseDirectory = "/var/lib/qemu-netctl"

    public init(networks: HostNetworkList = HostNetworkList(), report: @escaping (String) -> Void) {
        self.networks = networks
        self.report = report
    }

    // MARK: What users ask for

    /// - adoptingBridge: the bridge is there already, and stays as it is
    public func create(_ network: HostNetwork, adoptingBridge: Bool) throws {
        try oneAtATime {
            try networks.checkIsFree(network)
            let exists = Self.bridgeExists(network.bridge)
            if exists && !adoptingBridge {
                throw VMCtlError.configError("this computer has a bridge \(network.bridge) already: "
                    + "see vmctl network import")
            }
            if !exists && adoptingBridge {
                throw VMCtlError.configError("there is no bridge \(network.bridge)")
            }
            try networks.save(network)
            try setUp(network)
        }
    }

    /// The network for a subnet, made if there is none, and set up
    public func ensure(subnet: String) throws -> HostNetwork {
        try oneAtATime {
            if let network = try networks.all().first(where: { $0.subnet == subnet }) {
                try setUp(network)
                return network
            }
            let network = try networks.newNetwork(forSubnet: subnet, isTaken: Self.bridgeExists)
            try networks.checkIsFree(network)
            try networks.save(network)
            try setUp(network)
            return network
        }
    }

    public func reload(_ name: String) throws {
        try oneAtATime { try setUp(networks.find(name)) }
    }

    /// - force: also with VMs on it
    public func delete(_ name: String, force: Bool) throws {
        try oneAtATime {
            let network = try networks.find(name)
            guard force || !Self.bridgeIsUsed(network.bridge) else {
                throw VMCtlError.configError("VMs are using \(name): stop them first, or add --force")
            }
            stopDHCP(network.bridge)
            _ = try? runProgram("nft", ["delete", "table", "inet", Self.firewallTable(network.bridge)])
            if firewalldIsRunning {
                _ = try? runProgram("firewall-cmd", ["--zone=trusted", "--remove-interface=\(network.bridge)"])
            }
            _ = try? runProgram("ip", ["link", "delete", network.bridge, "type", "bridge"])
            try changePermissions { Self.permissions($0, without: network) }
            try networks.remove(network)
        }
    }

    // MARK: Looking, which doesn't take root

    /// The bridge for a subnet, if its network is set up and working
    public static func workingBridge(forSubnet subnet: String,
                                     networks: HostNetworkList = HostNetworkList()) -> String? {
        guard let network = try? networks.all().first(where: { $0.subnet == subnet }),
              bridgeExists(network.bridge), !network.dhcp || dhcpIsRunning(network.bridge) else { return nil }
        return network.bridge
    }

    public static func bridgeExists(_ bridge: String) -> Bool {
        FileManager.default.fileExists(atPath: "/sys/class/net/\(bridge)")
    }

    private static func bridgeIsUsed(_ bridge: String) -> Bool {
        let members = try? FileManager.default.contentsOfDirectory(atPath: "/sys/class/net/\(bridge)/brif")
        return members?.isEmpty == false
    }

    public static func dhcpIsRunning(_ bridge: String) -> Bool { dhcpProcess(bridge) != nil }

    // MARK: Setting up

    private func setUp(_ network: HostNetwork) throws {
        let bridge = network.bridge
        let subnet = try IPv4Subnet(network.subnet)
        if !Self.bridgeExists(bridge) {
            try runProgram("ip", ["link", "add", "name", bridge, "type", "bridge"])
        }
        try runProgram("ip", ["addr", "replace", "\(network.gateway)/\(subnet.prefixLength)", "dev", bridge])
        try runProgram("ip", ["link", "set", bridge, "up"])
        trustInFirewalld(bridge)            // before DHCP, which it would block
        if network.nat {
            try setUpNAT(network)
            try allowForwarding()
        }
        stopDHCP(bridge)
        if network.dhcp { try startDHCP(network) }
        try changePermissions { Self.permissions(Self.permissions($0, without: network), with: network) }
    }

    /// Fedora, openSUSE and others have firewalld, which blocks interfaces it
    /// doesn't know. The setting lasts until the bridge is gone.
    private func trustInFirewalld(_ bridge: String) {
        guard firewalldIsRunning else { return }
        do {
            try runProgram("firewall-cmd", ["--zone=trusted", "--change-interface=\(bridge)"])
        } catch {
            report("Warning: firewalld may block \(bridge): \(error.localizedDescription)")
        }
    }

    private var firewalldIsRunning: Bool {
        (try? runProgram("systemctl", ["is-active", "--quiet", "firewalld"])) != nil
            && ThisComputer().findProgram("firewall-cmd") != nil
    }

    // MARK: NAT

    static func firewallTable(_ bridge: String) -> String { "qemu-netctl-\(bridge)" }

    /// Connections from the VMs to elsewhere come from this computer.
    static func firewallRules(for network: HostNetwork) -> String {
        """
        table inet \(firewallTable(network.bridge)) {
            chain postrouting {
                type nat hook postrouting priority srcnat; policy accept;
                ip saddr \(network.subnet) oifname != "\(network.bridge)" masquerade
            }
        }

        """
    }

    private func setUpNAT(_ network: HostNetwork) throws {
        _ = try? runProgram("nft", ["delete", "table", "inet", Self.firewallTable(network.bridge)])
        try runProgram("nft", ["-f", "-"], input: Self.firewallRules(for: network))
    }

    /// Now, and after this computer restarts
    private func allowForwarding() throws {
        if !FileManager.default.fileExists(atPath: Self.forwardingFile) {
            try FileManager.default.createDirectory(
                atPath: "/etc/sysctl.d", withIntermediateDirectories: true)
            try replaceFile(Self.forwardingFile, with: "# For the networks of VMs (vmctl)\nnet.ipv4.ip_forward=1\n")
        }
        let now = try? String(contentsOfFile: "/proc/sys/net/ipv4/ip_forward", encoding: .utf8)
        if now?.hasPrefix("1") != true {
            try runProgram("sysctl", ["-q", "-w", "net.ipv4.ip_forward=1"])
        }
    }

    // MARK: DHCP

    static func dhcpArguments(for network: HostNetwork) throws -> [String] {
        let subnet = try IPv4Subnet(network.subnet)
        // The first quarter is for addresses that people give out themselves
        let first = min(max(2, subnet.numberOfAddresses / 4), subnet.numberOfAddresses - 1)
        return [
            "--strict-order",
            "--pid-file=\(runDirectory)/\(network.bridge).pid",
            "--conf-file=/dev/null",                // not this computer's own settings
            "--interface=\(network.bridge)",
            "--bind-interfaces",
            "--except-interface=lo",
            "--listen-address=\(network.gateway)",
            "--dhcp-range=\(subnet.address(first)),\(subnet.lastAddress),\(subnet.mask),12h",
            "--dhcp-leasefile=\(leaseDirectory)/\(network.bridge).leases",
            "--dhcp-no-override",
            "--dhcp-authoritative",
            "--no-hosts",
            "--no-resolv",
            "--server=1.1.1.1",
            "--server=9.9.9.9",
            "--dhcp-option=3,\(network.gateway)",   // the router
            "--dhcp-option=6,1.1.1.1,9.9.9.9",      // the name servers
        ]
    }

    private func startDHCP(_ network: HostNetwork) throws {
        for directory in [Self.runDirectory, Self.leaseDirectory] {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        }
        try runProgram("dnsmasq", Self.dhcpArguments(for: network))     // goes on in the background
    }

    private func stopDHCP(_ bridge: String) {
        guard let process = Self.dhcpProcess(bridge) else { return }
        kill(process, SIGTERM)
        // The next one needs its address
        for _ in 0..<50 where Self.dhcpProcess(bridge) != nil { Thread.sleep(forTimeInterval: 0.05) }
        try? FileManager.default.removeItem(atPath: "\(Self.runDirectory)/\(bridge).pid")
    }

    private static func dhcpProcess(_ bridge: String) -> pid_t? {
        guard let text = try? String(contentsOfFile: "\(runDirectory)/\(bridge).pid", encoding: .utf8),
              let process = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              // The number may be another program's by now
              let name = try? String(contentsOfFile: "/proc/\(process)/comm", encoding: .utf8),
              name.hasPrefix("dnsmasq") else { return nil }
        return process
    }

    // MARK: Permission for QEMU

    private static func startMark(_ network: HostNetwork) -> String { "# BEGIN qemu-netctl: \(network.name)" }
    private static func endMark(_ network: HostNetwork) -> String { "# END qemu-netctl: \(network.name)" }

    static func permissions(_ text: String, with network: HostNetwork) -> String {
        let start = text.isEmpty || text.hasSuffix("\n") ? text : text + "\n"
        return start + "\(startMark(network))\nallow \(network.bridge)\n\(endMark(network))\n"
    }

    static func permissions(_ text: String, without network: HostNetwork) -> String {
        var lines = text.components(separatedBy: "\n")
        while let start = lines.firstIndex(of: startMark(network)),
              let end = lines[start...].firstIndex(of: endMark(network)) {
            lines.removeSubrange(start...end)
        }
        return lines.joined(separator: "\n")
    }

    private func changePermissions(_ change: (String) -> String) throws {
        let old = (try? String(contentsOfFile: Self.permissionsFile, encoding: .utf8)) ?? ""
        let new = change(old)
        guard new != old else { return }
        try FileManager.default.createDirectory(atPath: "/etc/qemu", withIntermediateDirectories: true)
        try replaceFile(Self.permissionsFile, with: new)
    }

    // MARK: Locking

    /// Two VMs that start at the same time may want the same network.
    private func oneAtATime<Result>(_ work: () throws -> Result) throws -> Result {
        let file = open("/run/qemu-netctl.lock", O_CREAT | O_RDWR, 0o600)
        guard file >= 0, flock(file, LOCK_EX) == 0 else {
            throw VMCtlError.configError("cannot lock /run/qemu-netctl.lock")
        }
        defer { close(file) }
        return try work()
    }
}
