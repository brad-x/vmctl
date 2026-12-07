import Foundation
import AppKit
import Combine

// MARK: - Model

/// A JSON value from qemuctl's vm.yml (strings, numbers, booleans, lists,
/// maps), as `qemuctl list --json` reports it.
enum JSONValue: Codable, Equatable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case array([JSONValue])
    case object([String: JSONValue])
    case null

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .number(let n): try c.encode(n)
        case .bool(let b): try c.encode(b)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        case .null: try c.encodeNil()
        }
    }

    /// The value as text: numbers without a trailing ".0".
    var text: String? {
        switch self {
        case .string(let s): return s
        case .number(let n): return n == n.rounded() ? String(Int(n)) : String(n)
        case .bool(let b): return b ? "true" : "false"
        default: return nil
        }
    }
}

/// One QEMU VM managed by qemuctl (`qemuctl list --json`).
struct QEMUVM: Codable, Identifiable, Equatable {
    let name: String
    let state: String
    let pid: Int?
    let dir: String
    let architecture: String
    /// NICs disconnected with `qemuctl link --down` in the running QEMU;
    /// nil from a qemuctl without the link command.
    let linksDown: [Int]?
    let config: [String: JSONValue]

    enum CodingKeys: String, CodingKey {
        case name, state, pid, dir, architecture, config
        case linksDown = "links_down"
    }

    /// Sidebar selection tag; prefixed so it can't collide with a
    /// Virtualization-framework VM of the same name.
    var id: String { QEMUVM.tag(for: name) }
    static func tag(for name: String) -> String { "qemu:" + name }

    var isRunning: Bool { state == "running" }

    /// Last path component ("MacOS_9" for "Classic/MacOS_9").
    var leafName: String { String(name.split(separator: "/").last ?? Substring(name)) }
    /// Folder part ("Classic" for "Classic/MacOS_9"), nil at the top level.
    var folder: String? {
        let parts = name.split(separator: "/")
        return parts.count > 1 ? parts.dropLast().joined(separator: "/") : nil
    }

    func string(_ key: String) -> String? { config[key]?.text }
    func bool(_ key: String) -> Bool {
        if case .bool(let b)? = config[key] { return b }
        return false
    }

    struct Network: Hashable {
        let mode: String
        let subnet: String?
        let bridge: String?
        let mac: String?
    }

    var networks: [Network] {
        guard case .array(let items)? = config["NETWORKS"] else { return [] }
        return items.compactMap { item in
            guard case .object(let o) = item else { return nil }
            return Network(mode: o["MODE"]?.text ?? "?", subnet: o["SUBNET"]?.text,
                           bridge: o["BRIDGE"]?.text, mac: o["MAC"]?.text)
        }
    }

    var disks: [String] {
        guard case .array(let items)? = config["DISKS"] else { return [] }
        return items.compactMap { $0.text }
    }

    struct Share: Hashable {
        var tag: String
        var path: String
        var readOnly: Bool
        var type: String
    }

    var shareEntries: [Share] {
        guard case .array(let items)? = config["SHARES"] else { return [] }
        return items.compactMap { item in
            guard case .object(let o) = item else { return nil }
            var ro = false
            if case .bool(let b)? = o["READONLY"] { ro = b }
            return Share(tag: o["TAG"]?.text ?? "", path: o["PATH"]?.text ?? "",
                         readOnly: ro, type: o["TYPE"]?.text ?? "9p")
        }
    }

    var shares: [String] {
        guard case .array(let items)? = config["SHARES"] else { return [] }
        return items.compactMap { item in
            guard case .object(let o) = item else { return item.text }
            let path = o["PATH"]?.text ?? o["SOURCE"]?.text ?? "?"
            let tag = o["TAG"]?.text ?? o["NAME"]?.text
            return tag.map { "\($0): \(path)" } ?? path
        }
    }

    /// The hvdbt engine runs x86 guests on Apple silicon (see qemuctl's
    /// hvdbt_applies()).
    var hvdbtApplies: Bool {
        Host.isAppleSilicon && (architecture == "x86_64" || architecture == "i386")
    }
}

/// What `qemuctl options` offers for one VM: the TUI's graphics devices,
/// the CPU models of its QEMU binary and the host's Metal GPUs.
struct QEMUOptions: Decodable {
    struct Choice: Decodable, Hashable {
        let label: String
        let value: String
    }
    let graphicsDrivers: [Choice]
    let cpuModels: [Choice]
    let glDevices: [Choice]

    enum CodingKeys: String, CodingKey {
        case graphicsDrivers = "graphics_drivers"
        case cpuModels = "cpu_models"
        case glDevices = "gl_devices"
    }
}

enum Host {
    /// Apple silicon, also when this app runs under Rosetta (where
    /// #if arch(arm64) would say otherwise).
    static let isAppleSilicon: Bool = {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("hw.optional.arm64", &value, &size, nil, 0) == 0 && value == 1
    }()

    /// The Mac's architecture as qemuctl names it.
    static var architecture: String { isAppleSilicon ? "aarch64" : "x86_64" }
}

// MARK: - qemuctl runner

enum QEMUCtlError: LocalizedError {
    case notFound
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .notFound:
            return "qemuctl not found (looked in ~/.local/bin, /opt/local/bin, /usr/local/bin, /opt/homebrew/bin)"
        case .failed(let msg):
            return msg
        }
    }
}

/// Runs the qemuctl CLI. The app never builds QEMU command lines itself:
/// qemuctl owns VM configs and QEMU knowledge.
struct QEMUCtl {
    static let searchPaths = [
        NSString(string: "~/.local/bin/qemuctl").expandingTildeInPath,
        "/opt/local/bin/qemuctl",
        "/usr/local/bin/qemuctl",
        "/opt/homebrew/bin/qemuctl",
    ]

    /// QEMUCTL_PATH in the environment overrides the search (development).
    static var binary: String? {
        if let override = ProcessInfo.processInfo.environment["QEMUCTL_PATH"],
           FileManager.default.isExecutableFile(atPath: override) {
            return override
        }
        return searchPaths.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// PATH for qemuctl and the QEMU, vmnet-helper and swtpm it starts: GUI
    /// apps get only /usr/bin:/bin:/usr/sbin:/sbin.
    static var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        let extra = ["/opt/local/bin", "/opt/local/sbin", "/opt/homebrew/bin",
                     "/usr/local/bin", "/opt/vmnet-helper/bin",
                     NSString(string: "~/.local/bin").expandingTildeInPath]
        env["PATH"] = (extra + [env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"])
            .joined(separator: ":")
        return env
    }

    struct Result {
        let output: String
        let error: String
        let status: Int32
    }

    /// Run `qemuctl <args>` off the main thread.
    static func run(_ args: [String]) async throws -> Result {
        guard let bin = binary else { throw QEMUCtlError.notFound }
        return try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: bin)
                proc.arguments = args
                proc.environment = environment
                proc.standardInput = FileHandle.nullDevice
                let out = Pipe(), err = Pipe()
                proc.standardOutput = out
                proc.standardError = err
                do {
                    try proc.run()
                } catch {
                    cont.resume(throwing: error)
                    return
                }
                // Read before waiting so a full pipe can't block qemuctl
                let outData = out.fileHandleForReading.readDataToEndOfFile()
                let errData = err.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                cont.resume(returning: Result(
                    output: String(decoding: outData, as: UTF8.self),
                    error: String(decoding: errData, as: UTF8.self),
                    status: proc.terminationStatus))
            }
        }
    }

    /// Run and throw qemuctl's own message when it fails.
    @discardableResult
    static func check(_ args: [String]) async throws -> String {
        let r = try await run(args)
        guard r.status == 0 else {
            let msg = (r.error + "\n" + r.output)
                .split(separator: "\n").map(String.init)
                .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                .suffix(3).joined(separator: " ")
            throw QEMUCtlError.failed(msg.isEmpty ? "qemuctl \(args.first ?? "") failed (\(r.status))" : msg)
        }
        return r.output
    }

    static func list() async throws -> [QEMUVM] {
        let out = try await check(["list", "--json"])
        return try JSONDecoder().decode([QEMUVM].self, from: Data(out.utf8))
    }

    static func start(_ name: String, gui: Bool) async throws {
        try await check(["start", "-i", name, "--detach"] + (gui ? ["-g"] : []))
    }

    static func stop(_ name: String) async throws { try await check(["stop", "-i", name]) }
    static func hardStop(_ name: String) async throws { try await check(["hardstop", "-i", name]) }
    static func reset(_ name: String) async throws { try await check(["reset", "-i", name]) }
    static func attach(_ name: String, iso: String) async throws {
        try await check(["attach", "-i", name, "--cdrom", iso])
    }
    static func detach(_ name: String) async throws { try await check(["detach", "-i", name]) }
    static func link(_ name: String, nic: Int, up: Bool) async throws {
        try await check(["link", "-i", name, "--nic", String(nic), up ? "--up" : "--down"])
    }

    /// `qemuctl edit -i NAME <flags>`; flags as qemuctl spells them.
    static func edit(_ name: String, _ flags: [String]) async throws {
        try await check(["edit", "-i", name] + flags)
    }

    static func create(_ name: String, _ flags: [String]) async throws {
        try await check(["create", "-i", name] + flags)
    }

    /// The running VM's display, through the QEMU monitor's screendump.
    // MARK: Folders (directories under qemuctl's base path)

    /// Choices for the detail view's menus (`qemuctl options -i`); nil when
    /// this qemuctl predates the command.
    static func options(_ name: String) async -> QEMUOptions? {
        guard let out = try? await check(["options", "-i", name]) else { return nil }
        return try? JSONDecoder().decode(QEMUOptions.self, from: Data(out.utf8))
    }

    static func folders() async throws -> [String] {
        let out = try await check(["folders"])
        return try JSONDecoder().decode([String].self, from: Data(out.utf8))
    }
    static func makeFolder(_ path: String) async throws { try await check(["mkdir", "-i", path]) }
    static func removeFolder(_ path: String) async throws { try await check(["rmdir", "-i", path]) }
    static func moveFolder(_ path: String, to new: String) async throws {
        try await check(["mvdir", "-i", path, "--to", new])
    }
    /// Move or rename a VM (qemuctl refuses while it runs).
    static func moveVM(_ name: String, to new: String) async throws {
        try await check(["edit", "-i", name, "--rename", new])
    }

    // MARK: List edits (each replaces the whole list)

    static func networkFlags(_ nets: [QEMUVM.Network]) -> [String] {
        guard !nets.isEmpty else { return ["--network", "none"] }
        return nets.flatMap { n -> [String] in
            var spec = "mode=\(n.mode)"
            if n.mode == "bridged" { spec += ",bridge=\(n.bridge ?? "en0")" }
            else { spec += ",subnet=\(n.subnet ?? "192.168.105.0/24")" }
            if let mac = n.mac, !mac.isEmpty { spec += ",mac=\(mac)" }
            return ["--network", spec]
        }
    }

    /// Disks: existing ones by name, new ones with a size.
    static func diskFlags(_ disks: [(name: String, size: String?)]) -> [String] {
        disks.flatMap { d -> [String] in
            ["--disk", "name=\(d.name)" + (d.size.map { ",size=\($0)" } ?? "")]
        }
    }

    static func shareFlags(_ shares: [QEMUVM.Share]) -> [String] {
        guard !shares.isEmpty else { return ["--share", "none"] }
        return shares.flatMap { sh -> [String] in
            ["--share", "type=\(sh.type),tag=\(sh.tag),path=\(sh.path),readonly=\(sh.readOnly)"]
        }
    }

    static func screenshot(_ name: String) async -> NSImage? {
        let path = NSTemporaryDirectory() + "qemuctl-shot-\(UUID().uuidString).png"
        defer { try? FileManager.default.removeItem(atPath: path) }
        guard (try? await check(["screenshot", "-i", name, "-o", path])) != nil else {
            return nil
        }
        return NSImage(contentsOfFile: path)
    }
}

// MARK: - View model

@MainActor
class QEMUManager: ObservableObject {
    @Published var vms: [QEMUVM] = []
    /// Folders under qemuctl's base path (empty ones too)
    @Published var folders: [String] = []
    /// Called with (old path, new path) after a VM or folder moved, so the
    /// selection can follow it.
    var onMoved: ((String, String) -> Void)?
    @Published var actionInProgress: String?
    @Published var lastError: String?
    /// Whether qemuctl is installed at all; the QEMU section is hidden if not.
    @Published var available = QEMUCtl.binary != nil

    func refresh() async {
        available = QEMUCtl.binary != nil
        guard available else { vms = []; return }
        do {
            let list = try await QEMUCtl.list()
            if list != vms { vms = list }
            let dirs = (try? await QEMUCtl.folders()) ?? []
            if dirs != folders { folders = dirs }
        } catch {
            lastError = "qemuctl list failed: \(error.localizedDescription)"
        }
    }

    func vm(tag: String?) -> QEMUVM? {
        guard let tag else { return nil }
        return vms.first { $0.id == tag }
    }

    /// Run one qemuctl action for a VM, showing progress and errors.
    func perform(_ name: String, settle: Double = 1.0,
                 _ action: @escaping () async throws -> Void) async {
        actionInProgress = name
        lastError = nil
        defer { actionInProgress = nil }
        do {
            try await action()
            try? await Task.sleep(nanoseconds: UInt64(settle * 1_000_000_000))
        } catch {
            lastError = error.localizedDescription
        }
        await refresh()
    }

    func start(_ name: String, gui: Bool) async {
        await perform(name) { try await QEMUCtl.start(name, gui: gui) }
    }
    func stop(_ name: String) async {
        // qemuctl stop waits for the guest (up to 120 s) before quitting it
        await perform(name, settle: 0.5) { try await QEMUCtl.stop(name) }
    }
    func hardStop(_ name: String) async {
        await perform(name) { try await QEMUCtl.hardStop(name) }
    }
    func reset(_ name: String) async {
        await perform(name, settle: 0) { try await QEMUCtl.reset(name) }
    }

    /// Move a VM or folder into `folder` ("" = top level). Refused while the
    /// VM, or any VM in the folder, runs.
    func move(_ item: String, into folder: String) async {
        let isFolder = item.hasPrefix(QEMUManager.folderPrefix)
        let path = isFolder ? String(item.dropFirst(QEMUManager.folderPrefix.count)) : item
        let leaf = path.split(separator: "/").last.map(String.init) ?? path
        let target = folder.isEmpty ? leaf : folder + "/" + leaf
        guard target != path, !(folder + "/").hasPrefix(path + "/") else { return }
        if !isFolder, vms.first(where: { $0.name == path })?.isRunning == true {
            lastError = "\(path) is running: stop it before moving it"
            return
        }
        if isFolder, vms.contains(where: { $0.name.hasPrefix(path + "/") && $0.isRunning }) {
            lastError = "\(path) has running VMs: stop them before moving it"
            return
        }
        var moved = false
        await perform(path, settle: 0) {
            if isFolder { try await QEMUCtl.moveFolder(path, to: target) }
            else { try await QEMUCtl.moveVM(path, to: target) }
            moved = true
        }
        if moved { onMoved?(path, target) }
    }

    /// Drag payload prefix for folders (VMs are dragged by name).
    static let folderPrefix = "folder:"

    /// Bring the VM's QEMU window to the front. QEMU draws its own Cocoa
    /// window, so there is nothing to embed; activate its process instead.
    func showDisplay(_ vm: QEMUVM) {
        guard let pid = vm.pid,
              let app = NSRunningApplication(processIdentifier: pid_t(pid)) else {
            lastError = "\(vm.name) has no window: start it with GUI on to get one"
            return
        }
        app.activate()
    }
}
