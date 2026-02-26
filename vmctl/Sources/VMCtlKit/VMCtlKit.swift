import Foundation
import CryptoKit
import Yams

// MARK: - UUID5

extension UUID {
    public static let namespaceDNS = UUID(uuidString: "6ba7b810-9dad-11d1-80b4-00c04fd430c8")!

    public static func v5(namespace: UUID, name: String) -> UUID {
        let nsBytes = withUnsafeBytes(of: namespace.uuid) { Array($0) }
        let hash = Array(Insecure.SHA1.hash(data: nsBytes + Array(name.utf8)))
        var b = Array(hash.prefix(16))
        b[6] = (b[6] & 0x0F) | 0x50
        b[8] = (b[8] & 0x3F) | 0x80
        return UUID(uuid: (b[0],b[1],b[2],b[3],b[4],b[5],b[6],b[7],
                           b[8],b[9],b[10],b[11],b[12],b[13],b[14],b[15]))
    }
}

// MARK: - Configuration Models

public struct VMConfig: Codable {
    public var vm: VMSettings
    public var networks: [NetworkConfig]
    public var extra_disks: [ExtraDiskConfig]?
    public var shared_folders: [SharedFolderConfig]?

    public init(vm: VMSettings, networks: [NetworkConfig], extra_disks: [ExtraDiskConfig]? = nil,
                shared_folders: [SharedFolderConfig]? = nil) {
        self.vm = vm; self.networks = networks; self.extra_disks = extra_disks
        self.shared_folders = shared_folders
    }
}

public struct VMSettings: Codable {
    public var name: String
    public var cpus: Int
    public var memory_mb: Int
    public var disk: String
    public var efi_store: String

    public init(name: String, cpus: Int, memory_mb: Int, disk: String, efi_store: String) {
        self.name = name; self.cpus = cpus; self.memory_mb = memory_mb
        self.disk = disk; self.efi_store = efi_store
    }
}

public struct NetworkConfig: Codable {
    public var name: String
    public var mode: String
    public var start_address: String?
    public var end_address: String?
    public var subnet_mask: String?
    public var interface: String?

    public init(name: String, mode: String, start_address: String? = nil,
                end_address: String? = nil, subnet_mask: String? = nil, interface: String? = nil) {
        self.name = name; self.mode = mode; self.start_address = start_address
        self.end_address = end_address; self.subnet_mask = subnet_mask; self.interface = interface
    }
}

public struct ExtraDiskConfig: Codable {
    public var name: String
    public var path: String
    public init(name: String, path: String) { self.name = name; self.path = path }
}

public struct SharedFolderConfig: Codable, Equatable {
    public var path: String
    public var tag: String
    public init(path: String, tag: String) { self.path = path; self.tag = tag }
}

// MARK: - State Models

public struct VMState: Codable {
    public var vfkit_pid: Int
    public var vm_name: String
    public var started_at: String
    public var networks: [VMNetState]
}

public struct VMNetState: Codable {
    public var name: String
    public var socket: String
    public var mac: String
    public var vmnet_pid: Int
}

// MARK: - List Entry

public struct VMEntry: Codable, Identifiable {
    public var id: String { name }
    public let name: String
    public let dir: String
    public let status: String
    public let pid: Int?
    public let started_at: String?
    public let cpus: Int?
    public let memory_mb: Int?
    public let interfaces: [String: InterfaceInfo]
    public let shared_folders: [SharedFolderConfig]?

    public struct InterfaceInfo: Codable {
        public let mac: String
        public let ip: String?
    }

    public var isRunning: Bool { status == "running" }

    public var sortedInterfaces: [(name: String, mac: String, ip: String?)] {
        interfaces.map { ($0.key, $0.value.mac, $0.value.ip) }.sorted { $0.name < $1.name }
    }

    public var memoryFormatted: String {
        guard let mb = memory_mb else { return "—" }
        return mb >= 1024 ? "\(mb / 1024) GB" : "\(mb) MB"
    }
}

// MARK: - Errors

public enum VMCtlError: LocalizedError {
    case vmNotFound(String)
    case vmAlreadyExists(String)
    case vmAlreadyRunning(String, Int)
    case vmNotRunning(String)
    case startTimeout(String, URL)
    case invalidNetworkSpec(String)
    case invalidSize(String)
    case configError(String)
    case forkFailed
    case socketTimeout(String)

    public var errorDescription: String? {
        switch self {
        case .vmNotFound(let n): return "VM '\(n)' not found in ~/.vfkit"
        case .vmAlreadyExists(let n): return "VM '\(n)' already exists"
        case .vmAlreadyRunning(let n, let p): return "VM '\(n)' is already running (PID \(p))"
        case .vmNotRunning(let n): return "VM '\(n)' is not running"
        case .startTimeout(let n, let log): return "VM '\(n)' failed to start within 15s — check \(log.path)"
        case .invalidNetworkSpec(let s): return "Invalid network spec: \(s)"
        case .invalidSize(let s): return "Invalid size: \(s)"
        case .configError(let s): return "Config error: \(s)"
        case .forkFailed: return "fork() failed"
        case .socketTimeout(let p): return "Timeout waiting for socket \(p)"
        }
    }
}

// MARK: - Network Spec Parsing

public struct NetworkSpec {
    public static func parse(_ spec: String) throws -> NetworkConfig {
        var parts: [String: String] = [:]
        for item in spec.split(separator: ",") {
            guard let eq = item.firstIndex(of: "=") else {
                throw VMCtlError.invalidNetworkSpec("Expected key=value in '\(item)'")
            }
            let k = String(item[item.startIndex..<eq]).trimmingCharacters(in: .whitespaces)
            let v = String(item[item.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            parts[k] = v
        }
        guard let name = parts["name"] else { throw VMCtlError.invalidNetworkSpec("Missing 'name'") }
        guard let mode = parts["mode"] else { throw VMCtlError.invalidNetworkSpec("Missing 'mode'") }

        switch mode {
        case "shared":
            guard let s = parts["start"], let e = parts["end"], let m = parts["mask"] else {
                throw VMCtlError.invalidNetworkSpec("Shared requires start, end, mask")
            }
            return NetworkConfig(name: name, mode: mode, start_address: s, end_address: e, subnet_mask: m)
        case "bridged":
            guard let iface = parts["interface"] else {
                throw VMCtlError.invalidNetworkSpec("Bridged requires 'interface'")
            }
            return NetworkConfig(name: name, mode: mode, interface: iface)
        default:
            throw VMCtlError.invalidNetworkSpec("Unknown mode: \(mode)")
        }
    }

    public static var defaultShared: NetworkConfig {
        NetworkConfig(name: "eth0", mode: "shared", start_address: "10.0.4.10",
                      end_address: "10.0.4.200", subnet_mask: "255.255.255.0")
    }
}

// MARK: - String Helpers

extension StringProtocol {
    func leftPad(toLength len: Int, with char: Character) -> String {
        let s = String(self)
        return s.count >= len ? s : String(repeating: char, count: len - s.count) + s
    }
}

// MARK: - VMCtl

public class VMCtl {
    public static var vfkitHome: URL {
        let home = ProcessInfo.processInfo.environment["HOME"] ?? "/Users/\(NSUserName())"
        return URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent(".vfkit")
    }

    /// Resolved path to vfkit, found via known paths or `brew list`
    public private(set) static var vfkitBin: String?

    /// Resolved path to vmnet-helper, found via known paths or `brew list`
    public private(set) static var vmnetHelperBin: String?

    /// Check for required binaries. Returns list of missing ones (empty = all good).
    public static func resolveDependencies() -> [String] {
        var missing: [String] = []

        vfkitBin = findVfkit()
        if vfkitBin == nil {
            missing.append("vfkit (install via: brew install vfkit)")
        }

        vmnetHelperBin = findVmnetHelper()
        if vmnetHelperBin == nil {
            missing.append("vmnet-helper (install via: brew install vmnet-helper)")
        }

        return missing
    }

    private static func findVfkit() -> String? {
        let knownPaths = [
            "/usr/local/bin/vfkit",
            "/opt/homebrew/bin/vfkit",
            "/opt/vfkit/bin/vfkit",
        ]
        for p in knownPaths {
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }

        guard let output = try? shellOutput(["/usr/local/bin/brew", "list", "vfkit"]) else {
            return nil
        }
        for line in output.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasSuffix("/vfkit") {
                if FileManager.default.isExecutableFile(atPath: trimmed) {
                    return trimmed
                }
            }
        }
        return nil
    }

    private static func findVmnetHelper() -> String? {
        let knownPaths = [
            "/opt/vmnet-helper/bin/vmnet-helper",
            "/usr/local/bin/vmnet-helper",
            "/opt/homebrew/bin/vmnet-helper",
        ]
        for p in knownPaths {
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }

        guard let output = try? shellOutput(["/usr/local/bin/brew", "list", "vmnet-helper"]) else {
            return nil
        }
        for line in output.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasSuffix("/vmnet-helper") && !trimmed.hasSuffix("/vmnet-client") {
                if FileManager.default.isExecutableFile(atPath: trimmed) {
                    return trimmed
                }
            }
        }
        return nil
    }

    public init() {}

    // MARK: Path Resolution

    public struct VMPaths {
        public let dir: URL
        public let config: URL
        public let log: URL
        public let state: URL
        public let macDir: URL
        public let vmID: String
    }

    public func resolveVMDir(_ name: String) throws -> URL {
        let home = Self.vfkitHome
        let direct = home.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: direct.appendingPathComponent("vm.yaml").path) {
            return direct
        }
        if let dirs = try? FileManager.default.contentsOfDirectory(
            at: home, includingPropertiesForKeys: nil
        ) {
            for d in dirs {
                let cfgPath = d.appendingPathComponent("vm.yaml")
                guard FileManager.default.fileExists(atPath: cfgPath.path) else { continue }
                if let cfg = try? loadConfig(cfgPath),
                   cfg.vm.name.lowercased() == name.lowercased() {
                    return d
                }
            }
        }
        throw VMCtlError.vmNotFound(name)
    }

    public func vmPaths(_ dir: URL) -> VMPaths {
        let macDir = dir.appendingPathComponent("mac_addrs")
        try? FileManager.default.createDirectory(at: macDir, withIntermediateDirectories: true)
        let uuidFile = dir.appendingPathComponent("vm.uuid")
        let vmID: String
        if let existing = try? String(contentsOf: uuidFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines) {
            vmID = existing
        } else {
            vmID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            try? vmID.appending("\n").write(to: uuidFile, atomically: true, encoding: .utf8)
        }
        return VMPaths(
            dir: dir, config: dir.appendingPathComponent("vm.yaml"),
            log: dir.appendingPathComponent("vm.log"), state: dir.appendingPathComponent("vm.state"),
            macDir: macDir, vmID: vmID
        )
    }

    // MARK: Config I/O

    public func loadConfig(_ path: URL) throws -> VMConfig {
        let text = try String(contentsOf: path, encoding: .utf8)
        return try YAMLDecoder().decode(VMConfig.self, from: text)
    }

    public func saveConfig(_ config: VMConfig, to path: URL) throws {
        let text = try YAMLEncoder().encode(config)
        try text.write(to: path, atomically: true, encoding: .utf8)
    }

    // MARK: MAC Handling

    public func macForInterface(vmID: String, ifname: String, macDir: URL) -> String {
        let macFile = macDir.appendingPathComponent("\(vmID)_\(ifname).mac")
        if let existing = try? String(contentsOf: macFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines) {
            return existing
        }
        let u = UUID.v5(namespace: .namespaceDNS, name: "\(vmID):\(ifname)")
        let hex = u.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let raw = String(hex.prefix(10))
        let mac = "02:" + stride(from: 0, to: 10, by: 2).map { i in
            let s = raw.index(raw.startIndex, offsetBy: i)
            let e = raw.index(s, offsetBy: 2)
            return String(raw[s..<e])
        }.joined(separator: ":")
        try? mac.appending("\n").write(to: macFile, atomically: true, encoding: .utf8)
        return mac
    }

    // MARK: IP Lookup

    public static func lookupIP(forMAC mac: String) -> String? {
        let norm = normalizeMAC(mac)
        if let ip = parseDHCPDLeases(targetMAC: norm) { return ip }
        return parseARPTable(strippedMAC: stripLeadingZerosMAC(mac))
    }

    public static func normalizeMAC(_ mac: String) -> String {
        mac.split(separator: ":").map {
            $0.lowercased().leftPad(toLength: 2, with: "0")
        }.joined(separator: ":")
    }

    public static func stripLeadingZerosMAC(_ mac: String) -> String {
        mac.split(separator: ":").map {
            let s = $0.lowercased().drop(while: { $0 == "0" })
            return s.isEmpty ? "0" : String(s)
        }.joined(separator: ":")
    }

    private static func parseDHCPDLeases(targetMAC: String) -> String? {
        guard let text = try? String(contentsOfFile: "/var/db/dhcpd_leases", encoding: .utf8)
        else { return nil }
        var ip: String?
        for line in text.components(separatedBy: .newlines) {
            let l = line.trimmingCharacters(in: .whitespaces)
            if l.hasPrefix("ip_address=") {
                ip = String(l.dropFirst(11))
            } else if l.hasPrefix("hw_address=") {
                var hw = String(l.dropFirst(11))
                if let comma = hw.firstIndex(of: ",") { hw = String(hw[hw.index(after: comma)...]) }
                if normalizeMAC(hw) == targetMAC, let ip { return ip }
            } else if l == "}" {
                ip = nil
            }
        }
        return nil
    }

    private static func parseARPTable(strippedMAC: String) -> String? {
        guard let out = try? shellOutput(["/usr/sbin/arp", "-a"]) else { return nil }
        for line in out.components(separatedBy: .newlines) {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            if parts.count >= 4, parts[3].lowercased() == strippedMAC {
                return parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "()"))
            }
        }
        return nil
    }

    // MARK: State Management

    public func loadState(_ stateFile: URL) -> VMState? {
        guard let data = try? Data(contentsOf: stateFile),
              let state = try? JSONDecoder().decode(VMState.self, from: data) else { return nil }
        return state
    }

    public func saveState(_ stateFile: URL, vfkitPID: Int, vmName: String,
                          networks: [(name: String, socket: String, mac: String, pid: Int)]) {
        let state = VMState(
            vfkit_pid: vfkitPID, vm_name: vmName,
            started_at: ISO8601DateFormatter().string(from: Date()),
            networks: networks.map { VMNetState(name: $0.name, socket: $0.socket, mac: $0.mac, vmnet_pid: $0.pid) }
        )
        if let data = try? JSONEncoder().encode(state) {
            var json = String(data: data, encoding: .utf8) ?? "{}"
            json += "\n"
            try? json.write(to: stateFile, atomically: true, encoding: .utf8)
        }
    }

    public func clearState(_ stateFile: URL) {
        try? FileManager.default.removeItem(at: stateFile)
    }

    public static func pidAlive(_ pid: Int) -> Bool {
        kill(pid_t(pid), 0) == 0
    }

    // MARK: Size Parsing

    public static func parseSizeMiB(_ s: String) throws -> Int {
        let t = s.trimmingCharacters(in: .whitespaces)
        let units: [Character: Int] = ["M": 1, "G": 1024, "T": 1024 * 1024]
        if let last = t.last?.uppercased().first, let mult = units[last] {
            guard let val = Double(t.dropLast()) else { throw VMCtlError.invalidSize(s) }
            return Int(val * Double(mult))
        }
        guard let val = Int(t) else { throw VMCtlError.invalidSize(s) }
        return val
    }

    public static func parseSizeBytes(_ s: String) throws -> Int {
        try parseSizeMiB(s) * 1024 * 1024
    }

    // MARK: Environment

    public static func extendedEnv() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        var extraPaths: [String] = []
        if let helper = vmnetHelperBin {
            let dir = URL(fileURLWithPath: helper).deletingLastPathComponent().path
            extraPaths.append(dir)
        }
        if let vfkit = vfkitBin {
            let vfkitDir = URL(fileURLWithPath: vfkit).deletingLastPathComponent().path
            extraPaths.append(vfkitDir)
        }
        let extra = extraPaths.joined(separator: ":")
        env["PATH"] = extra + ":" + (env["PATH"] ?? "/usr/bin:/bin")
        return env
    }

    // MARK: Shell Helpers

    public static func shellOutput(_ args: [String]) throws -> String {
        let proc = Process()
        let pipe = Pipe()
        proc.executableURL = URL(fileURLWithPath: args[0])
        proc.arguments = Array(args.dropFirst())
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        proc.environment = extendedEnv()
        try proc.run()
        proc.waitUntilExit()
        return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    }

    // MARK: - Commands

    // MARK: list

    public func list() throws -> [VMEntry] {
        let home = Self.vfkitHome
        guard FileManager.default.fileExists(atPath: home.path) else { return [] }
        let names = try FileManager.default.contentsOfDirectory(atPath: home.path)
        let dirs = names.sorted().compactMap { name -> URL? in
            let url = home.appendingPathComponent(name)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir),
                  isDir.boolValue else { return nil }
            return url
        }

        var results: [VMEntry] = []
        var seen = Set<String>()

        for dir in dirs {
            let cfgPath = dir.appendingPathComponent("vm.yaml")
            guard FileManager.default.fileExists(atPath: cfgPath.path) else { continue }
            let real = dir.resolvingSymlinksInPath().path
            guard !seen.contains(real) else { continue }
            seen.insert(real)

            guard let cfg = try? loadConfig(cfgPath) else { continue }
            let paths = vmPaths(dir)

            var macs: [String: String] = [:]
            if let macFiles = try? FileManager.default.contentsOfDirectory(
                at: paths.macDir, includingPropertiesForKeys: nil
            ) {
                for f in macFiles where f.pathExtension == "mac" {
                    let stem = f.deletingPathExtension().lastPathComponent
                    let ifname = stem.contains("_")
                        ? String(stem.split(separator: "_", maxSplits: 1).last!) : stem
                    macs[ifname] = (try? String(contentsOf: f, encoding: .utf8))?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                }
            }

            var status = "stopped"
            var pid: Int?
            var startedAt: String?
            var ips: [String: String] = [:]

            if let state = loadState(paths.state) {
                if Self.pidAlive(state.vfkit_pid) {
                    status = "running"
                    pid = state.vfkit_pid
                    startedAt = state.started_at
                    for net in state.networks {
                        if let ip = Self.lookupIP(forMAC: net.mac) { ips[net.name] = ip }
                    }
                }
            }

            let ifaces = Dictionary(uniqueKeysWithValues: macs.map { k, v in
                (k, VMEntry.InterfaceInfo(mac: v, ip: ips[k]))
            })

            results.append(VMEntry(
                name: cfg.vm.name, dir: dir.path, status: status, pid: pid,
                started_at: startedAt, cpus: cfg.vm.cpus, memory_mb: cfg.vm.memory_mb,
                interfaces: ifaces, shared_folders: cfg.shared_folders
            ))
        }
        return results
    }

    // MARK: status

    public func status(name: String, clean: Bool = false) throws -> (entry: VMEntry?, state: VMState?) {
        let dir = try resolveVMDir(name)
        let paths = vmPaths(dir)
        let cfg = try loadConfig(paths.config)

        guard let state = loadState(paths.state) else { return (nil, nil) }

        if !Self.pidAlive(state.vfkit_pid) {
            if clean { clearState(paths.state) }
            return (nil, nil)
        }

        var ips: [String: String] = [:]
        for net in state.networks {
            if let ip = Self.lookupIP(forMAC: net.mac) { ips[net.name] = ip }
        }

        var macs: [String: String] = [:]
        for net in state.networks { macs[net.name] = net.mac }
        let ifaces = Dictionary(uniqueKeysWithValues: macs.map { k, v in
            (k, VMEntry.InterfaceInfo(mac: v, ip: ips[k]))
        })

        let entry = VMEntry(
            name: cfg.vm.name, dir: dir.path, status: "running", pid: state.vfkit_pid,
            started_at: state.started_at, cpus: cfg.vm.cpus, memory_mb: cfg.vm.memory_mb,
            interfaces: ifaces, shared_folders: cfg.shared_folders
        )
        return (entry, state)
    }

    // MARK: updateConfig

    public func updateConfig(name: String, cpus: Int? = nil, memoryMB: Int? = nil,
                              sharedFolders: [SharedFolderConfig]? = nil,
                              networks: [NetworkConfig]? = nil) throws {
        let dir = try resolveVMDir(name)
        let cfgPath = dir.appendingPathComponent("vm.yaml")
        var cfg = try loadConfig(cfgPath)
        if let cpus { cfg.vm.cpus = cpus }
        if let memoryMB { cfg.vm.memory_mb = memoryMB }
        if let sharedFolders { cfg.shared_folders = sharedFolders.isEmpty ? nil : sharedFolders }
        if let networks { cfg.networks = networks }
        try saveConfig(cfg, to: cfgPath)
    }

    // MARK: start

    public func start(name: String, iso: String? = nil, gui: Bool = false) throws {
        // Ensure dependencies are resolved
        let missing = Self.resolveDependencies()
        if !missing.isEmpty {
            throw VMCtlError.configError("Missing dependencies:\n" + missing.joined(separator: "\n"))
        }

        guard let vfkitPath = Self.vfkitBin else {
            throw VMCtlError.configError("vfkit not found. Install via: brew install vfkit")
        }

        let dir = try resolveVMDir(name)
        let paths = vmPaths(dir)

        if let state = loadState(paths.state), Self.pidAlive(state.vfkit_pid) {
            throw VMCtlError.vmAlreadyRunning(state.vm_name, state.vfkit_pid)
        }
        clearState(paths.state)

        let cfg = try loadConfig(paths.config)
        let vmCfg = cfg.vm

        var disk = URL(fileURLWithPath: vmCfg.disk)
        if !vmCfg.disk.hasPrefix("/") { disk = dir.appendingPathComponent(vmCfg.disk) }
        var efiStore = URL(fileURLWithPath: vmCfg.efi_store)
        if !vmCfg.efi_store.hasPrefix("/") { efiStore = dir.appendingPathComponent(vmCfg.efi_store) }

        var vfkitCmd = [
            vfkitPath,
            "--cpus", String(vmCfg.cpus),
            "--memory", String(vmCfg.memory_mb),
            "--bootloader", "efi,variable-store=\(efiStore.path),create",
            "--device", "virtio-blk,path=\(disk.path)",
            "--device", "virtio-rng",
            "--device", "virtio-vsock,port=5000,socketURL=/tmp/\(vmCfg.name)-socket.sock,listen",
        ]

        if let iso {
            vfkitCmd += ["--device", "usb-mass-storage,path=\(iso),readonly"]
        }
        if gui {
            vfkitCmd += [
                "--gui",
                "--device", "virtio-gpu,width=1280,height=800",
                "--device", "virtio-input,keyboard",
                "--device", "virtio-input,pointing",
            ]
        }

        for sf in cfg.shared_folders ?? [] {
            vfkitCmd += ["--device", "virtio-fs,sharedDir=\(sf.path),mountTag=\(sf.tag)"]
        }

        try runDaemon(vmCfg: vmCfg, netsCfg: cfg.networks, paths: paths,
                      vfkitCmd: vfkitCmd, extraDisks: cfg.extra_disks ?? [])
    }

    public func waitForStart(name: String, timeout: TimeInterval = 15) throws -> VMState {
        let dir = try resolveVMDir(name)
        let paths = vmPaths(dir)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let state = loadState(paths.state), state.vfkit_pid > 0 {
                return state
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        throw VMCtlError.startTimeout(name, paths.log)
    }

    // MARK: stop

    public func stop(name: String) throws {
        let dir = try resolveVMDir(name)
        let paths = vmPaths(dir)
        guard let state = loadState(paths.state) else {
            throw VMCtlError.vmNotRunning(name)
        }

        let pid = state.vfkit_pid
        if !Self.pidAlive(pid) {
            clearState(paths.state)
            return
        }

        kill(pid_t(pid), SIGTERM)

        let deadline = Date().addingTimeInterval(15)
        while Self.pidAlive(pid) && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.5)
        }
        if Self.pidAlive(pid) {
            kill(pid_t(pid), SIGKILL)
        }

        Thread.sleep(forTimeInterval: 1)

        if let st = loadState(paths.state) {
            for net in st.networks {
                if Self.pidAlive(net.vmnet_pid) {
                    kill(pid_t(net.vmnet_pid), SIGTERM)
                }
            }
            clearState(paths.state)
        }
    }

    // MARK: create

    public func create(
        name: String, cpus: Int = 4, memory: String = "4G", disk: String = "64G",
        networks: [NetworkConfig]? = nil, extraDisks: [(name: String, size: String)]? = nil
    ) throws {
        let vmDir = Self.vfkitHome.appendingPathComponent(name)
        guard !FileManager.default.fileExists(atPath: vmDir.path) else {
            throw VMCtlError.vmAlreadyExists(name)
        }

        let memMB = try Self.parseSizeMiB(memory)
        let rootBytes = try Self.parseSizeBytes(disk)
        let nets = networks ?? [NetworkSpec.defaultShared]

        try FileManager.default.createDirectory(
            at: vmDir.appendingPathComponent("mac_addrs"), withIntermediateDirectories: true)

        let vmID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        try vmID.appending("\n").write(
            to: vmDir.appendingPathComponent("vm.uuid"), atomically: true, encoding: .utf8)

        let rootImg = vmDir.appendingPathComponent("vfkit.img")
        FileManager.default.createFile(atPath: rootImg.path, contents: nil)
        let fh = try FileHandle(forWritingTo: rootImg)
        fh.truncateFile(atOffset: UInt64(rootBytes))
        fh.closeFile()

        var cfg = VMConfig(
            vm: VMSettings(name: name, cpus: cpus, memory_mb: memMB,
                           disk: "vfkit.img", efi_store: "efi-variable-store"),
            networks: nets
        )

        if let extras = extraDisks {
            var diskConfigs: [ExtraDiskConfig] = []
            for d in extras {
                let imgName = "\(d.name).img"
                let imgPath = vmDir.appendingPathComponent(imgName)
                let bytes = try Self.parseSizeBytes(d.size)
                FileManager.default.createFile(atPath: imgPath.path, contents: nil)
                let dfh = try FileHandle(forWritingTo: imgPath)
                dfh.truncateFile(atOffset: UInt64(bytes))
                dfh.closeFile()
                diskConfigs.append(ExtraDiskConfig(name: d.name, path: imgName))
            }
            cfg.extra_disks = diskConfigs
        }

        try saveConfig(cfg, to: vmDir.appendingPathComponent("vm.yaml"))

        let paths = vmPaths(vmDir)
        for net in nets {
            _ = macForInterface(vmID: paths.vmID, ifname: net.name, macDir: paths.macDir)
        }
    }

    // MARK: - Daemon

    private func waitForSocket(_ path: String, timeout: TimeInterval = 10) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !FileManager.default.fileExists(atPath: path) {
            if Date() >= deadline { throw VMCtlError.socketTimeout(path) }
            Thread.sleep(forTimeInterval: 0.5)
        }
    }

    private func runDaemon(vmCfg: VMSettings, netsCfg: [NetworkConfig],
                           paths: VMPaths, vfkitCmd: [String],
                           extraDisks: [ExtraDiskConfig]) throws {
        let env = Self.extendedEnv()

        // Open log file
        if !FileManager.default.fileExists(atPath: paths.log.path) {
            FileManager.default.createFile(atPath: paths.log.path, contents: nil)
        }
        guard let logFH = FileHandle(forWritingAtPath: paths.log.path) else {
            throw VMCtlError.configError("Cannot open log file \(paths.log.path)")
        }
        logFH.seekToEndOfFile()

        func log(_ msg: String) {
            logFH.write(Data("[daemon] \(msg)\n".utf8))
        }

        // Start vmnet-helpers
        guard let helperBin = Self.vmnetHelperBin else {
            throw VMCtlError.configError("vmnet-helper not found. Install via: brew install vmnet-helper")
        }

        var networks: [(name: String, socket: String, mac: String, pid: Int, proc: Process)] = []

        for net in netsCfg {
            let socket = "/tmp/vmnet-\(net.name)-\(UUID().uuidString)"
            log("[\(net.name)] \(net.mode) -> \(socket)")

            var cmd: [String]
            switch net.mode {
            case "shared":
                cmd = ["sudo", helperBin, "--socket", socket,
                       "--operation-mode", "shared",
                       "--start-address", net.start_address ?? "",
                       "--end-address", net.end_address ?? "",
                       "--subnet-mask", net.subnet_mask ?? ""]
            case "bridged":
                cmd = ["sudo", helperBin, "--socket", socket,
                       "--operation-mode", "bridged",
                       "--shared-interface", net.interface ?? ""]
            default:
                throw VMCtlError.configError("Invalid network mode: \(net.mode)")
            }

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
            proc.arguments = Array(cmd.dropFirst())
            proc.standardOutput = logFH
            proc.standardError = logFH
            proc.environment = env

            try proc.run()
            try waitForSocket(socket)

            let mac = macForInterface(vmID: paths.vmID, ifname: net.name, macDir: paths.macDir)
            log("[\(net.name)] mac=\(mac)")
            networks.append((net.name, socket, mac, Int(proc.processIdentifier), proc))
        }

        // Build full vfkit command
        var fullCmd = vfkitCmd

        for d in extraDisks {
            var dpath = URL(fileURLWithPath: d.path)
            if !d.path.hasPrefix("/") { dpath = paths.dir.appendingPathComponent(d.path) }
            fullCmd += ["--device", "virtio-blk,path=\(dpath.path)"]
        }

        for net in networks {
            fullCmd += ["--device", "virtio-net,unixSocketPath=\(net.socket),mac=\(net.mac)"]
        }

        log("Starting vfkit: \(fullCmd.joined(separator: " "))")

        let vfkitProc = Process()
        vfkitProc.executableURL = URL(fileURLWithPath: fullCmd[0])
        vfkitProc.arguments = Array(fullCmd.dropFirst())
        vfkitProc.standardOutput = logFH
        vfkitProc.standardError = logFH
        vfkitProc.environment = env

        try vfkitProc.run()

        Thread.sleep(forTimeInterval: 1)
        if !vfkitProc.isRunning {
            log("vfkit exited immediately with code \(vfkitProc.terminationStatus)")
            for n in networks { n.proc.terminate() }
            throw VMCtlError.configError("vfkit exited immediately with code \(vfkitProc.terminationStatus)")
        }

        // Write state
        saveState(paths.state, vfkitPID: Int(vfkitProc.processIdentifier),
                  vmName: vmCfg.name,
                  networks: networks.map { ($0.name, $0.socket, $0.mac, $0.pid) })
        log("Monitoring vfkit PID \(vfkitProc.processIdentifier)")

        // Monitor in a detached background thread — cleanup when vfkit exits
        let statePath = paths.state
        let vmctl = self
        Thread.detachNewThread {
            vfkitProc.waitUntilExit()
            log("vfkit (PID \(vfkitProc.processIdentifier)) exited with code \(vfkitProc.terminationStatus)")

            log("Cleaning up vmnet helpers")
            for n in networks {
                n.proc.terminate()
                log("Sent SIGTERM to vmnet-helper PID \(n.pid)")
            }
            vmctl.clearState(statePath)
            log("State cleared, monitor thread exiting")
            logFH.closeFile()
        }
    }
}
