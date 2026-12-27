import Foundation

/// What building a QEMU command needs to know about this computer. The tests
/// use a made-up one, so they can check Linux commands on a Mac.
public protocol QEMUHost {
    var isMac: Bool { get }
    /// This computer's processor, by QEMU's name ("aarch64")
    var processor: String { get }

    func fileExists(_ path: String) -> Bool
    /// The full path of a program on the PATH
    func findProgram(_ name: String) -> String?
    /// Whether a QEMU program knows a type of device
    func qemuHasDevice(_ device: String, program: String) -> Bool
    /// The device file for a disk of this computer
    func deviceFile(forDisk path: String) -> String
    /// macOS: the program that connects a VM to a network without root
    var vmnetHelper: String? { get }
    var vmnetHelperNeedsRoot: Bool { get }
    /// Linux: the bridge that VMs on this subnet share, set up if needed; nil
    /// without qemu-netctl, which does that
    func bridge(forSubnet subnet: String) -> String?
}

/// The computer vmctl runs on.
public struct ThisComputer: QEMUHost {
    public init() {}

    #if os(macOS)
    public let isMac = true
    #else
    public let isMac = false
    #endif

    public var processor: String {
        #if arch(arm64)
        return "aarch64"
        #else
        return "x86_64"
        #endif
    }

    public func fileExists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    public func findProgram(_ name: String) -> String? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        // Apps don't get the PATH that a terminal has
        let others = ["/opt/local/bin", "/opt/local/sbin", "/opt/homebrew/bin", "/usr/local/bin",
                      NSString(string: "~/.local/bin").expandingTildeInPath]
        return (path.split(separator: ":").map(String.init) + others).map { "\($0)/\(name)" }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public func qemuHasDevice(_ device: String, program: String) -> Bool {
        // The help of one device, as "-device help" leaves out those that a
        // machine creates itself
        let help = programOutput(program, ["-device", device + ",help"], showsErrors: false)
        return help?.contains("\(device) options:") ?? false
    }

    public func deviceFile(forDisk path: String) -> String {
        let file = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        // On a Mac /dev/rdisk4 is /dev/disk4 without the cache in between
        guard isMac, file.hasPrefix("/dev/disk") else { return file }
        return file.replacingOccurrences(of: "/dev/disk", with: "/dev/rdisk")
    }

    public var vmnetHelper: String? {
        // MacPorts first: the installer's own folder in /opt may hold an
        // older release, which can't run on macOS 26
        let places = [
            "/opt/local/bin/vmnet-helper",
            "/opt/vmnet-helper/bin/vmnet-helper",
            "/usr/local/bin/vmnet-helper",
            "/opt/homebrew/opt/vmnet-helper/libexec/vmnet-helper",
            "/opt/homebrew/bin/vmnet-helper",
        ]
        return places.first { FileManager.default.isExecutableFile(atPath: $0) }
            ?? findProgram("vmnet-helper")
    }

    /// From macOS 26 on it runs as the user.
    public var vmnetHelperNeedsRoot: Bool {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion < 26
    }

    public func bridge(forSubnet subnet: String) -> String? {
        guard let netctl = findProgram("qemu-netctl") else { return nil }
        let name = programOutput(netctl, ["ensure", "--subnet", subnet])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return name?.isEmpty == false ? name : nil
    }
}

/// What a program prints; nil if it can't be started or fails.
func programOutput(_ program: String, _ arguments: [String], showsErrors: Bool = true) -> String? {
    let process = Process()
    let pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: program)
    process.arguments = arguments
    process.standardOutput = pipe
    if !showsErrors { process.standardError = FileHandle.nullDevice }
    do {
        try process.run()
    } catch {
        return nil
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { return nil }
    return String(decoding: data, as: UTF8.self)
}
