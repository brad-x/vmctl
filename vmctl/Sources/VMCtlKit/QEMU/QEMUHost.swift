import Foundation

/// What building a QEMU command needs to know about this computer. The tests
/// use a made-up one, so they can check Linux commands on a Mac.
public protocol QEMUHost {
    var isMac: Bool { get }
    /// This computer's processor, by QEMU's name ("aarch64")
    var processor: String { get }

    func fileExists(_ path: String) -> Bool
    /// The full path of a program: the one in vmctl.app, or on the PATH
    func findProgram(_ name: String) -> String?
    /// Whether a QEMU program knows a type of device
    func qemuHasDevice(_ device: String, program: String) -> Bool
    /// QEMU's names for the kinds of display a QEMU program has
    func displays(of program: String) -> Set<String>
    /// Whether a QEMU program has this kind of character device
    func hasChardev(_ kind: String, program: String) -> Bool
    /// Whether a QEMU program takes this value for -display
    func qemuAcceptsDisplay(_ display: String, program: String) -> Bool
    /// The device file for a disk of this computer
    func deviceFile(forDisk path: String) -> String
    /// macOS: the program that connects a VM to a network without root
    var vmnetHelper: String? { get }
    /// The firmware that came with vmctl, if any
    var bundledFirmware: String? { get }
    /// Whether a program is the one that came with vmctl
    func isBundled(_ program: String) -> Bool
    /// Linux: the bridge that VMs on this subnet share, set up if possible; nil
    /// if it isn't, as that takes root
    func bridge(forSubnet subnet: String) -> String?
}

extension QEMUHost {
    /// Whether PC guests can have System Management Mode, in which firmware
    /// guards its settings. Hypervisor.framework on Intel Macs has none.
    var hasSystemManagementMode: Bool { !(isMac && processor == "x86_64") }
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
        if let program = BundledPrograms.find(name) { return program }
        let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        // Apps don't get the PATH that a terminal has
        let others = ["/opt/local/bin", "/opt/local/sbin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/sbin",
                      "/sbin",
                      NSString(string: "~/.local/bin").expandingTildeInPath]
        return (path.split(separator: ":").map(String.init) + others).map { "\($0)/\(name)" }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public func qemuHasDevice(_ device: String, program: String) -> Bool {
        // The help of one device, as "-device help" leaves out those that a
        // machine creates itself
        let help = try? runProgram(program, ["-device", device + ",help"])
        return help?.contains("\(device) options:") ?? false
    }

    public func displays(of program: String) -> Set<String> { QEMUProgram.inspect(program).displays }

    public func hasChardev(_ kind: String, program: String) -> Bool {
        QEMUProgram.inspect(program).chardevs.contains(kind)
    }

    public func qemuAcceptsDisplay(_ display: String, program: String) -> Bool {
        // It checks the first one, and then only prints the help for the second
        (try? runProgram(program, ["-display", display, "-display", "help"])) != nil
    }

    public func deviceFile(forDisk path: String) -> String {
        let file = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        // On a Mac /dev/rdisk4 is /dev/disk4 without the cache in between
        guard isMac, file.hasPrefix("/dev/disk") else { return file }
        return file.replacingOccurrences(of: "/dev/disk", with: "/dev/rdisk")
    }

    public var vmnetHelper: String? {
        if let program = BundledPrograms.find("vmnet-helper") { return program }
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

    public var bundledFirmware: String? { BundledPrograms.firmware }

    public func isBundled(_ program: String) -> Bool { BundledPrograms.contains(program) }

    public func bridge(forSubnet subnet: String) -> String? {
        if let bridge = HostNetworkSetup.workingBridge(forSubnet: subnet) { return bridge }
        // Without asking for a password: nobody may be there to type it
        guard let vmctl = Self.vmctl,
              let answer = try? runProgram("sudo", ["-n", vmctl, "network", "ensure", "--subnet", subnet]) else {
            return nil
        }
        return answer.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Linux: this program, to run it again as root
    private static let vmctl = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe")
}
