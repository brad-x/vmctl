import Foundation
import Yams

/// Settings to give a QEMU VM, new or existing. Those that are nil stay as
/// they are, and an empty text goes back to vmctl's own choice. See QEMUConfig
/// for what they mean.
public struct QEMUSettings {
    public var architecture: QEMUArchitecture?
    public var cpuType: String?
    public var cpuTopology: String?
    public var memorySize: String?
    /// A QEMU program to use instead of vmctl's
    public var program: String?

    /// "efi" or "bios"
    public var firmwareType: String?
    public var customFirmwarePath: String?
    public var secureBoot: Bool?
    public var tpm: Bool?
    public var clock: String?

    public var graphicsDevice: String?
    public var gpu: String?
    public var usesHybridEngine: Bool?
    public var displayType: String?
    public var usbVersion: String?
    public var usbTablet: Bool?
    public var sharedClipboard: Bool?

    // Each of these replaces the whole list
    public var disks: [QEMUDisk]?
    public var opticalDrives: [OpticalDriveConfig]?
    public var networks: [QEMUNetwork]?
    public var shares: [QEMUShare]?

    /// A file to copy as the VM's UEFI settings, rather than QEMU's empty one
    public var firmwareSettingsFile: String?

    public init() {}
}

/// A disk image in a VM's directory
public struct QEMUDisk: Equatable {
    public var name: String
    /// To create it with, as "64G"; nil if it exists already
    public var size: String?

    public init(name: String, size: String? = nil) {
        self.name = name
        self.size = size
    }
}

// MARK: - Checking

extension QEMUSettings {
    /// Refuses what QEMU or vmctl can't work with, before anything is changed.
    func check() throws {
        if let memorySize, memorySize.range(of: #"^\d+(\.\d+)?[KMGTkmgt]?$"#, options: .regularExpression) == nil {
            throw VMCtlError.invalidSize(memorySize)
        }
        if let firmwareType, !["efi", "bios"].contains(firmwareType) {
            throw VMCtlError.configError("the firmware is efi or bios, not \(firmwareType)")
        }
        if let clock, !["utc", "localtime"].contains(clock) {
            throw VMCtlError.configError("the clock is utc or localtime, not \(clock)")
        }
        if let usbVersion, !["1.1", "2.0", "3.0"].contains(usbVersion) {
            throw VMCtlError.configError("the USB version is 1.1, 2.0 or 3.0, not \(usbVersion)")
        }
        if let program, !program.isEmpty {
            guard program.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: program) else {
                throw VMCtlError.configError("there is no program \(program) (give its full path)")
            }
            guard QEMUProgram.inspect(program).version != nil else {
                throw VMCtlError.configError("\(program) isn't a QEMU that runs VMs (qemu-system-…)")
            }
        }
        try opticalDrives?.checkAll()
        try networks?.forEach { try $0.check() }
        try checkDisks()
        try checkShares()
    }

    private func checkDisks() throws {
        var names = Set<String>()
        for disk in disks ?? [] {
            guard !disk.name.isEmpty else { throw VMCtlError.configError("a disk needs a name") }
            guard names.insert(disk.name).inserted else {
                throw VMCtlError.configError("two disks are called \(disk.name)")
            }
        }
    }

    private func checkShares() throws {
        var tags = Set<String>()
        for share in shares ?? [] {
            try share.check()
            guard tags.insert(share.tag).inserted else {
                throw VMCtlError.configError("two shared folders have the tag \(share.tag)")
            }
        }
    }
}

extension Array where Element == OpticalDriveConfig {
    public func checkAll() throws {
        guard count <= VMConfig.maxOpticalDrives else {
            throw VMCtlError.disc("a VM can have \(VMConfig.maxOpticalDrives) optical drives at most")
        }
        guard filter({ $0.boot == true }).count < 2 else {
            throw VMCtlError.disc("only one optical drive can be the one to boot from")
        }
    }
}

extension QEMUNetwork {
    func check() throws {
        switch mode {
        case "shared":
            _ = try IPv4Subnet(subnet ?? "")
        case "bridged":
            guard bridge?.isEmpty == false else {
                throw VMCtlError.invalidNetworkSpec("a bridged network needs the name of an interface")
            }
        default:
            throw VMCtlError.invalidNetworkSpec("the mode is shared or bridged, not \(mode)")
        }
    }

    /// QEMU's own range of addresses, with random numbers at the end
    public static func randomMAC() -> String {
        let end = (1...3).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }
        return "52:54:00:" + end.joined(separator: ":")
    }
}

extension QEMUShare {
    func check() throws {
        func invalid(_ reason: String) -> VMCtlError { .configError("shared folder \(tag): \(reason)") }

        // What both kinds of share, and every guest, can take as a name
        guard tag.range(of: "^[A-Za-z0-9_.-]{1,36}$", options: .regularExpression) != nil else {
            throw invalid("the tag can have up to 36 letters, digits and _.-")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              isDirectory.boolValue else { throw invalid("there is no folder \(path)") }

        switch type ?? "9p" {
        case "9p":
            let models = ["passthrough", "mapped-xattr", "mapped-file", "none"]
            if let securityModel, !models.contains(securityModel) {
                throw invalid("the security model is one of \(models.joined(separator: ", "))")
            }
            let forVirtiofs: [Any?] = [guestUserID, guestGroupID, hostUserID, hostGroupID,
                                       extendedAttributes, extendedAttributeMap]
            guard forVirtiofs.allSatisfy({ $0 == nil }) else {
                throw invalid("user and group IDs and extended attributes are for virtiofs")
            }
        case "virtiofs":
            #if os(macOS)
            throw invalid("virtiofs needs Linux; use 9p")
            #else
            let ids = [guestUserID, guestGroupID, hostUserID, hostGroupID].compactMap { $0 }
            guard ids.allSatisfy({ $0 >= 0 }) else { throw invalid("a user or group ID can't be negative") }
            guard hostUserID == nil || guestUserID != nil else { throw invalid("host_uid needs guest_uid") }
            guard hostGroupID == nil || guestGroupID != nil else { throw invalid("host_gid needs guest_gid") }
            guard extendedAttributeMap == nil || extendedAttributes == true else {
                throw invalid("xattrmap needs xattr=on")
            }
            #endif
        default:
            throw invalid("the type is 9p or virtiofs, not \(type ?? "")")
        }
    }
}

// MARK: - Writing to vm.yml

extension QEMUSettings {
    func write(to file: inout QEMUConfigFile) {
        let texts: [(QEMUConfig.CodingKeys, String?)] = [
            (.architectureName, architecture?.rawValue),
            (.cpuType, cpuType),
            (.cpuTopology, cpuTopology),
            (.memorySize, memorySize),
            (.customBinary, program),
            (.firmwareType, firmwareType),
            (.customFirmwarePath, customFirmwarePath),
            (.clock, clock),
            (.graphicsDevice, graphicsDevice),
            (.gpu, gpu),
            (.displayType, displayType),
            (.usbVersion, usbVersion),
        ]
        for case (let setting, let text?) in texts {
            file.set(setting, to: text.isEmpty ? nil : .text(text))
        }

        let flags: [(QEMUConfig.CodingKeys, Bool?)] = [
            (.secureBoot, secureBoot),
            (.tpm, tpm),
            (.usesHybridEngine, usesHybridEngine),
            (.usbTablet, usbTablet),
            (.sharedClipboard, sharedClipboard),
        ]
        for case (let setting, let flag?) in flags {
            file.set(setting, to: .flag(flag))
        }

        if let disks { file.set(.disks, to: Node(disks.map { .text($0.name) })) }
        if let opticalDrives { file.set(.optical, to: Node(opticalDrives.map(\.asQEMUSetting))) }
        if let networks { file.set(.networks, to: Node(networks.map(\.asSetting))) }
        if let shares { file.set(.shares, to: shares.isEmpty ? nil : Node(shares.map(\.asSetting))) }
    }
}

extension OpticalDriveConfig {
    var asQEMUSetting: Node {
        .dictionary([
            ("PATH", path.map(Node.text)),
            ("BOOT", boot == true ? .flag(true) : nil),
        ])
    }
}

extension QEMUNetwork {
    fileprivate var asSetting: Node {
        .dictionary([
            ("MODE", .text(mode)),
            ("SUBNET", subnet.map(Node.text)),
            ("BRIDGE", bridge.map(Node.text)),
            ("MAC", .text(mac)),
        ])
    }
}

extension QEMUShare {
    fileprivate var asSetting: Node {
        .dictionary([
            ("TYPE", .text(type ?? "9p")),
            ("TAG", .text(tag)),
            ("PATH", .text(path)),
            ("READONLY", .flag(readOnly ?? false)),
            ("SECURITY_MODEL", securityModel.map(Node.text)),
            ("VIRTIOFSD", virtiofsd.map(Node.text)),
            ("GUEST_UID", guestUserID.map(Node.number)),
            ("GUEST_GID", guestGroupID.map(Node.number)),
            ("HOST_UID", hostUserID.map(Node.number)),
            ("HOST_GID", hostGroupID.map(Node.number)),
            ("XATTR", extendedAttributes.map(Node.flag)),
            ("XATTRMAP", extendedAttributeMap.map(Node.text)),
        ])
    }
}
