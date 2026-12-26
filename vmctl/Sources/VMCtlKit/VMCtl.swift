import Foundation
import Yams

/// VMs, folders and their files: what every platform shares. Running
/// Virtualization VMs is in Mac/, which other platforms leave out.
public class VMCtl {
    /// Where VMs live: ~/.vmctl ($VMCTL_HOME overrides it), shared with
    /// qemuctl. A VM is a directory holding vm.yaml anywhere in the tree;
    /// directories that aren't VMs (of either kind) are folders.
    public static var vmctlHome: URL {
        let env = ProcessInfo.processInfo.environment
        if let dir = env["VMCTL_HOME"], !dir.isEmpty {
            return URL(fileURLWithPath: NSString(string: dir).expandingTildeInPath, isDirectory: true)
        }
        let home = env["HOME"] ?? "/Users/\(NSUserName())"
        return URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent(".vmctl")
    }

    /// The directories of the VMs (Virtualization's and QEMU's) and the
    /// folders under `vmctlHome`, in name order.
    /// Folders are paths relative to it ("Linux/Old"). The walk doesn't enter
    /// VM directories, hidden directories or symlinks.
    public static func scan() -> (vms: [URL], qemuVMs: [URL], folders: [String]) {
        let fm = FileManager.default
        var vms: [URL] = []
        var qemuVMs: [URL] = []
        var folders: [String] = []
        func walk(_ dir: URL, _ rel: String) {
            guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
            for name in names.sorted() where !name.hasPrefix(".") {
                let url = dir.appendingPathComponent(name)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { continue }
                if fm.fileExists(atPath: url.appendingPathComponent("vm.yaml").path) {
                    vms.append(url)
                    continue
                }
                let isLink = (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true
                guard !isLink else { continue }
                if qemuConfigFile(in: url) != nil {
                    qemuVMs.append(url)
                    continue
                }
                let path = rel.isEmpty ? name : rel + "/" + name
                folders.append(path)
                walk(url, path)
            }
        }
        walk(vmctlHome, "")
        return (vms, qemuVMs, folders)
    }

    /// The folder a VM directory is in ("Linux"), nil at the top level.
    public static func folder(of dir: URL) -> String? {
        let base = vmctlHome.standardizedFileURL.pathComponents
        let parts = dir.standardizedFileURL.deletingLastPathComponent().pathComponents
        guard parts.count > base.count, Array(parts.prefix(base.count)) == base else { return nil }
        return parts.dropFirst(base.count).joined(separator: "/")
    }

    /// Returns true if a process with the given PID is alive.
    public static func pidAlive(_ pid: Int) -> Bool {
        kill(pid_t(pid), 0) == 0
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

    /// A VM's directory, by its name (vm.yaml's name, in any folder) or by
    /// its path ("Linux/Debian").
    public func resolveVMDir(_ name: String) throws -> URL {
        let direct = Self.vmctlHome.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: direct.appendingPathComponent("vm.yaml").path) {
            return direct
        }
        for d in Self.scan().vms {
            if let cfg = try? loadConfig(d.appendingPathComponent("vm.yaml")),
               cfg.vm.name.lowercased() == name.lowercased() {
                return d
            }
        }
        throw VMCtlError.vmNotFound(name)
    }

    /// Refuses a name for a new VM that's taken, by a VM of either kind or a
    /// folder at the top level, or that has a slash (the folder is given
    /// separately).
    public func checkNewName(_ name: String) throws {
        guard !name.isEmpty, !name.contains("/"), !name.hasPrefix(".") else {
            throw VMCtlError.configError("'\(name)' isn't a VM name: no slashes or leading dot")
        }
        if (try? resolveVMDir(name)) != nil
            || FileManager.default.fileExists(atPath: Self.vmctlHome.appendingPathComponent(name).path) {
            throw VMCtlError.vmAlreadyExists(name)
        }
    }

    // Folders, for when qemuctl (which also renames its VMs) isn't installed

    public static func makeFolder(_ path: String) throws {
        let url = vmctlHome.appendingPathComponent(path)
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw VMCtlError.configError("\(path) already exists")
        }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    public static func removeFolder(_ path: String) throws {
        guard scan().folders.contains(path) else { throw VMCtlError.configError("\(path) is not a folder") }
        let url = vmctlHome.appendingPathComponent(path)
        let left = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
        guard left.allSatisfy({ $0 == ".DS_Store" }) else {
            throw VMCtlError.configError("\(path) is not empty")
        }
        try FileManager.default.removeItem(at: url)
    }

    public static func moveFolder(_ path: String, to new: String) throws {
        guard scan().folders.contains(path) else { throw VMCtlError.configError("\(path) is not a folder") }
        guard !(new + "/").hasPrefix(path + "/") else {
            throw VMCtlError.configError("cannot move \(path) into itself")
        }
        let target = vmctlHome.appendingPathComponent(new)
        guard !FileManager.default.fileExists(atPath: target.path) else {
            throw VMCtlError.configError("\(new) already exists")
        }
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: vmctlHome.appendingPathComponent(path), to: target)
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

    // MARK: State Management

    public func loadState(_ stateFile: URL) -> VMState? {
        guard let data = try? Data(contentsOf: stateFile),
              let state = try? JSONDecoder().decode(VMState.self, from: data) else { return nil }
        return state
    }

    public func saveState(_ stateFile: URL, hostPID: Int, vmName: String,
                          networks: [(name: String, socket: String, mac: String, pid: Int)]) {
        let state = VMState(
            host_pid: hostPID, vm_name: vmName,
            started_at: ISO8601DateFormatter().string(from: Date()),
            networks: networks.map { VMNetState(name: $0.name, socket: $0.socket, mac: $0.mac, vmnet_pid: $0.pid) },
            live_discs: true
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

    /// Whether a VM's process is alive (this one's or another's).
    public func isRunning(dir: URL) -> Bool {
        guard let state = loadState(vmPaths(dir).state) else { return false }
        return Self.pidAlive(state.host_pid)
    }
}
