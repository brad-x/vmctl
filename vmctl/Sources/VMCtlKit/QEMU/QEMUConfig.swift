import Foundation
import Yams

/// A QEMU VM's settings, as saved under "VM:" in its vm.yml.
///
/// Only a few settings are always there. The computed properties at the end
/// give the value to use when one is missing.
public struct QEMUConfig: Decodable {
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
    public var displayType: String?
    /// The display's number: VNC port 5900 + this
    public var vncDisplay: String?
    public var vncPassword: String?
    public var usbVersion: String?
    public var usbTablet: Bool?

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
        case displayType = "DISPLAY_TYPE"
        case vncDisplay = "VNC_PORT"
        case vncPassword = "VNC_PASSWORD"
        case usbVersion = "USB_VERSION"
        case usbTablet = "USB_TABLET"
    }
}

/// A network interface: "shared" (NAT) has a subnet, "bridged" the name of
/// the computer's interface.
public struct QEMUNetwork: Decodable {
    public var mode: String
    public var subnet: String?
    public var bridge: String?
    public var mac: String

    enum CodingKeys: String, CodingKey {
        case mode = "MODE", subnet = "SUBNET", bridge = "BRIDGE", mac = "MAC"
    }
}

/// A folder of this computer that the guest can mount by its tag.
public struct QEMUShare: Decodable {
    /// "9p" or "virtiofs" (Linux only)
    public var type: String?
    public var tag: String
    public var path: String
    public var readOnly: Bool?
    /// 9p: how file owners and permissions are kept
    public var securityModel: String?

    enum CodingKeys: String, CodingKey {
        case type = "TYPE", tag = "TAG", path = "PATH"
        case readOnly = "READONLY", securityModel = "SECURITY_MODEL"
    }
}

public struct QEMUOpticalDrive: Decodable {
    public var path: String?
    public var boot: Bool?

    enum CodingKeys: String, CodingKey {
        case path = "PATH", boot = "BOOT"
    }
}

/// The kinds of computer vmctl can emulate, by QEMU's names.
public enum QEMUArchitecture: String {
    case x86 = "x86_64"
    case arm = "aarch64"
    case powerPC = "ppc"
    case m68k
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
