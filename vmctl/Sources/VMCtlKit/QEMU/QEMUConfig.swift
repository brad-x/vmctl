import Foundation
import Yams

/// A QEMU VM's settings, as saved under "VM:" in its vm.yml.
///
/// Only a few settings are always there. The computed properties at the end
/// give the value to use when one is missing.
public struct QEMUConfig: Decodable, Equatable {
    /// The VM's path below ~/.vmctl ("Linux/Gentoo"). It comes from where the
    /// VM is, not from the file.
    public internal(set) var name = ""

    public var uuid: String
    public var architectureName: String?
    public var machineType: String?
    public var cpuType: String?
    public var cpuTopology: String?
    public var memorySize: String?
    /// A QEMU program to use instead of the one on the PATH
    public var customBinary: String?
    /// Arguments added at the end, each written as in a shell
    public var customArguments: [String]?

    public var firmwareType: String?
    public var customFirmwarePath: String?
    public var secureBoot: Bool?
    public var tpm: Bool?
    /// "localtime" or "utc"
    public var clock: String?

    /// Disk images: a file name in the VM's directory, or a full path
    public var disks: [String]?
    /// Disks of this computer, such as /dev/disk/by-id/…
    public var physicalDisks: [String]?
    public var optical: [QEMUOpticalDrive]?
    public var shares: [QEMUShare]?

    public var networks: [QEMUNetwork]?
    /// From before NETWORKS. Not used any more, only warned about.
    var oldNetworkMode: String?

    public var graphicsDevice: String?
    /// macOS: part of the name of the GPU to use for 3D
    public var gpu: String?
    /// PC guests on Apple silicon: run them with the HybridHypervisor engine
    public var usesHybridEngine: Bool?
    public var displayType: String?
    /// The display's number: VNC port 5900 + this
    public var vncDisplay: String?
    public var vncPassword: String?
    public var usbVersion: String?
    public var usbTablet: Bool?
    /// Whether vmctl's window shares the clipboard with the guest; on if unset
    public var sharedClipboard: Bool?

    enum CodingKeys: String, CodingKey {
        case uuid = "UUID"
        case architectureName = "ARCHITECTURE"
        case machineType = "MACHINE_TYPE"
        case cpuType = "CPU_TYPE"
        case cpuTopology = "CPU_TOPOLOGY"
        case memorySize = "MEMORY_SIZE_MB"
        case customBinary = "QEMU_CUSTOM_BINARY"
        case customArguments = "CUSTOM_ARGUMENTS"
        case firmwareType = "FIRMWARE_TYPE"
        case customFirmwarePath = "CUSTOM_EFI_PATH"
        case secureBoot = "SECURE_BOOT"
        case tpm = "TPM2_DEVICE"
        case clock = "RTC_BASE"
        case disks = "DISKS"
        case physicalDisks = "PHYSICAL_DISKS"
        case optical = "CDROMS"
        case shares = "SHARES"
        case networks = "NETWORKS"
        case oldNetworkMode = "NETWORK_MODE"
        case graphicsDevice = "GRAPHICS_DRIVER"
        case gpu = "GL_DEVICE"
        case usesHybridEngine = "HVDBT_ENGINE"
        case displayType = "DISPLAY_TYPE"
        case vncDisplay = "VNC_PORT"
        case vncPassword = "VNC_PASSWORD"
        case usbVersion = "USB_VERSION"
        case usbTablet = "USB_TABLET"
        case sharedClipboard = "SHARED_CLIPBOARD"
    }
}

/// A network interface: "shared" (NAT) has a subnet, "bridged" the name of
/// the computer's interface.
public struct QEMUNetwork: Decodable, Hashable {
    public var mode: String
    public var subnet: String?
    public var bridge: String?
    public var mac: String

    enum CodingKeys: String, CodingKey {
        case mode = "MODE", subnet = "SUBNET", bridge = "BRIDGE", mac = "MAC"
    }

    public init(mode: String, subnet: String? = nil, bridge: String? = nil, mac: String) {
        self.mode = mode
        self.subnet = subnet
        self.bridge = bridge
        self.mac = mac
    }
}

/// A folder of this computer that the guest can mount by its tag.
public struct QEMUShare: Decodable, Hashable {
    /// "9p" or "virtiofs" (Linux only)
    public var type: String?
    public var tag: String
    public var path: String
    public var readOnly: Bool?
    /// 9p: how file owners and permissions are kept
    public var securityModel: String?

    // virtiofs: the program, if it isn't on the PATH; which user and group of
    // the guest own the files, and as whom on this computer; and extended
    // attributes, which macOS guests need
    public var virtiofsd: String?
    public var guestUserID: Int?
    public var guestGroupID: Int?
    public var hostUserID: Int?
    public var hostGroupID: Int?
    public var extendedAttributes: Bool?
    public var extendedAttributeMap: String?

    enum CodingKeys: String, CodingKey {
        case type = "TYPE", tag = "TAG", path = "PATH"
        case readOnly = "READONLY", securityModel = "SECURITY_MODEL"
        case virtiofsd = "VIRTIOFSD"
        case guestUserID = "GUEST_UID", guestGroupID = "GUEST_GID"
        case hostUserID = "HOST_UID", hostGroupID = "HOST_GID"
        case extendedAttributes = "XATTR", extendedAttributeMap = "XATTRMAP"
    }

    /// A 9p share, which every host has
    public init(tag: String, path: String) {
        type = "9p"
        self.tag = tag
        self.path = path
        readOnly = false
        securityModel = "mapped-xattr"
    }
}

public struct QEMUOpticalDrive: Decodable, Equatable {
    public var path: String?
    public var boot: Bool?

    enum CodingKeys: String, CodingKey {
        case path = "PATH", boot = "BOOT"
    }
}

extension QEMUConfig {
    /// Whether a window shows each guest pixel as one pixel of a Retina
    /// screen: sharp and small. Otherwise it's as large as on other screens.
    /// On unless turned off.
    public var usesRetina: Bool {
        !(displayType ?? "").split(separator: ",").contains("retina=off")
    }

    /// DISPLAY_TYPE with one of its options changed
    /// - kind: what comes first if it's another kind of display so far
    public func displayType(setting option: String, to value: String, kind: String? = nil) -> String {
        let parts = (displayType ?? "").split(separator: ",").map(String.init)
        let kept = parts.dropFirst().filter { !$0.hasPrefix(option + "=") }
        let first = kind ?? parts.first ?? QEMUCommandBuilder.ownWindow
        return ([first] + kept + ["\(option)=\(value)"]).joined(separator: ",")
    }
}

/// The kinds of computer vmctl can emulate, by QEMU's names.
public enum QEMUArchitecture: String, CaseIterable {
    case x86 = "x86_64"
    case arm = "aarch64"
    case powerPC = "ppc"
    case m68k

    /// The most CPUs a computer of this kind can have; nil if there's no
    /// limit to think of
    public var maximumCPUs: Int? {
        switch self {
        case .x86, .arm: return nil
        case .powerPC, .m68k: return 1
        }
    }

    /// The most networks it can be on: a Quadra only has the network chip on
    /// its board. nil if there's no limit to think of
    public var maximumNetworks: Int? { self == .m68k ? 1 : nil }

    func checkNumber(of networks: [QEMUNetwork]) throws {
        if let maximum = maximumNetworks, networks.filter({ $0.mode != "none" }).count > maximum {
            throw VMCtlError.invalidNetworkSpec("this kind of Mac can only have one network")
        }
    }

    /// The MAC address that a guest has when this one is in its settings. The
    /// Quadra's network chip always has Apple's first three numbers.
    public func macAddressInGuest(for mac: String) -> String {
        let numbers = mac.split(separator: ":")
        guard self == .m68k, numbers.count == 6 else { return mac }
        return "08:00:07:" + numbers.suffix(3).joined(separator: ":")
    }
}

// MARK: - Values to use

extension QEMUConfig {
    public func architecture() throws -> QEMUArchitecture {
        let name = architectureName ?? QEMUArchitecture.x86.rawValue
        guard let architecture = QEMUArchitecture(rawValue: name) else {
            throw VMCtlError.configError("\(self.name): vmctl has no \(name) VMs")
        }
        return architecture
    }

    /// Whether the graphics device has 3D: virtio-vga-gl, virtio-gpu-gl-pci…
    var uses3D: Bool { Self.uses3D(graphicsDevice: graphicsDevice ?? "") }

    public static func uses3D(graphicsDevice: String) -> Bool {
        let device = graphicsDevice.prefix { $0 != "," }
        return device.hasSuffix("-gl") || device.contains("-gl-")
    }

    /// The number of processors. CPU_TOPOLOGY is "4", "cpus=4,sockets=1,…"
    /// or only "sockets=1,cores=2,threads=2".
    public var cpuCount: Int? {
        let parts = (cpuTopology ?? "1").split(separator: ",").map { $0.split(separator: "=") }
        if let total = parts.first(where: { $0.count == 1 || $0[0] == "cpus" }) {
            return total.last.flatMap { Int($0) }
        }
        let factors = parts.compactMap { Int($0[1]) }
        return factors.isEmpty ? nil : factors.reduce(1, *)
    }

    /// The memory in MB: a plain number is in MB already, and QEMU also takes
    /// "512M", "4G" or "1.5G".
    public var memoryMB: Int? {
        guard let text = memorySize?.uppercased(), let last = text.last else { return nil }
        let units: [Character: Double] = ["K": 1.0 / 1024, "M": 1, "G": 1024, "T": 1024 * 1024]
        let number = units[last] == nil ? text : String(text.dropLast())
        return Double(number).map { Int(($0 * (units[last] ?? 1)).rounded()) }
    }

    /// The port to connect a VNC viewer to
    public var vncPort: Int? { vncDisplay.flatMap { Int($0) }.map { 5900 + $0 } }

    /// A VM without a list of optical drives has one, and it's empty.
    public var opticalDrives: [OpticalDrive] {
        let drives = optical ?? [QEMUOpticalDrive()]
        return drives.enumerated().map { number, drive in
            OpticalDrive(drive: number, path: drive.path, boot: drive.boot ?? false)
        }
    }
}

// MARK: - Reading vm.yml

extension VMCtl {
    /// A QEMU VM's settings, by its path below ~/.vmctl ("Linux/Gentoo").
    public func loadQEMUConfig(_ name: String) throws -> QEMUConfig {
        let directory = Self.vmctlHome.appendingPathComponent(name)
        guard let file = Self.qemuConfigFile(in: directory) else {
            throw VMCtlError.vmNotFound(name)
        }
        struct File: Decodable {
            var VM: QEMUConfig
        }
        let text = try String(contentsOf: file, encoding: .utf8)
        var config = try YAMLDecoder().decode(File.self, from: text).VM
        config.name = name
        return config
    }

    /// vm.yml, or <directory's name>.yml as the first versions called it; nil
    /// if this isn't the directory of a QEMU VM.
    static func qemuConfigFile(in directory: URL) -> URL? {
        let names = ["vm.yml", directory.lastPathComponent + ".yml"]
        return names.map { directory.appendingPathComponent($0) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }
}
