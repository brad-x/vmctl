import Foundation

// MARK: - Configuration Models

public struct VMConfig: Codable {
    public var vm: VMSettings
    public var networks: [NetworkConfig]
    public var extra_disks: [ExtraDiskConfig]?
    public var shared_folders: [SharedFolderConfig]?
    /// Docker hosts only (os: docker)
    public var docker: DockerSettings?
    /// Optical drives; see opticalDrives
    public var cdroms: [OpticalDriveConfig]?

    public init(vm: VMSettings, networks: [NetworkConfig], extra_disks: [ExtraDiskConfig]? = nil,
                shared_folders: [SharedFolderConfig]? = nil, docker: DockerSettings? = nil) {
        self.vm = vm; self.networks = networks; self.extra_disks = extra_disks
        self.shared_folders = shared_folders; self.docker = docker
    }
}

public struct VMSettings: Codable {
    public var name: String
    public var cpus: Int
    public var memory_mb: Int
    public var disk: String
    /// EFI variable store, or a macOS guest's auxiliary storage
    public var efi_store: String
    /// "macos" for a macOS guest; absent for Linux/EFI guests
    public var os: String?
    /// Whether the VM's window shares the clipboard with the guest; on if unset
    public var clipboard: Bool?

    public init(name: String, cpus: Int, memory_mb: Int, disk: String, efi_store: String,
                os: String? = nil) {
        self.name = name; self.cpus = cpus; self.memory_mb = memory_mb
        self.disk = disk; self.efi_store = efi_store; self.os = os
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

    /// nil for bridged networks
    var sharedSubnet: IPv4Subnet? {
        guard mode == "shared", let start_address, let subnet_mask else { return nil }
        return try? IPv4Subnet(containing: start_address, mask: subnet_mask)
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
    public var host_pid: Int
    public var vm_name: String
    public var started_at: String
    public var networks: [VMNetState]
    /// The process that runs the VM takes DISC commands on its control socket
    public var live_discs: Bool?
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
    /// "vz" (Virtualization.framework) or "qemu"
    public let kind: String
    public let dir: String
    public let status: String
    public let pid: Int?
    public let started_at: String?
    public let cpus: Int?
    public let memory_mb: Int?
    public let interfaces: [String: InterfaceInfo]
    public let shared_folders: [SharedFolderConfig]?
    /// The folder under ~/.vmctl it's in ("Linux"), nil at the top level.
    public let folder: String?
    /// vm.yaml's os: "macos", "docker", nil for Linux/EFI guests
    public let os: String?
    public let cdroms: [OpticalDrive]
    /// Whether it can boot from a disc
    public let cdrom_boot_supported: Bool

    public var isDocker: Bool { os == "docker" }

    public struct InterfaceInfo: Codable {
        public let mac: String
        public let ip: String?

        public init(mac: String, ip: String?) {
            self.mac = mac; self.ip = ip
        }
    }

    public var isRunning: Bool { status == "running" }

    /// What to show when a running VM's IP address isn't known
    public static let unknownIP = "unknown"
    public static let unknownIPHelp = "The Mac doesn't know this guest's address yet. On a bridged network, "
        + "install the QEMU guest agent in the guest (qemu-guest-agent on Linux) to see it."

    public var sortedInterfaces: [(name: String, mac: String, ip: String?)] {
        interfaces.map { ($0.key, $0.value.mac, $0.value.ip) }.sorted { $0.name < $1.name }
    }

    public var memoryFormatted: String {
        guard let mb = memory_mb else { return "—" }
        return mb >= 1024 ? "\(mb / 1024) GB" : "\(mb) MB"
    }

    public init(name: String, dir: String, status: String, pid: Int?,
                started_at: String?, cpus: Int?, memory_mb: Int?,
                interfaces: [String: InterfaceInfo], shared_folders: [SharedFolderConfig]?,
                folder: String? = nil, os: String? = nil,
                cdroms: [OpticalDrive] = [], cdromBootSupported: Bool = false, kind: String = "vz") {
        self.kind = kind
        self.name = name; self.dir = dir; self.status = status; self.pid = pid
        self.started_at = started_at; self.cpus = cpus; self.memory_mb = memory_mb
        self.interfaces = interfaces; self.shared_folders = shared_folders
        self.folder = folder; self.os = os
        self.cdroms = cdroms; self.cdrom_boot_supported = cdromBootSupported
    }
}

/// The docker: section of a Docker host's vm.yaml.
public struct DockerSettings: Codable {
    /// The Alpine release that vmctl 0.4 and older used as the system. Hosts
    /// that still have it get the new system at their next start.
    var alpine: String?
    var branch: String?
    /// Mount the user's home folder at the same path in the guest
    public var share_home: Bool
    /// Minutes without docker connections or running containers after
    /// which a VM started on demand shuts down (0: never; unset: 15)
    public var idle_minutes: Int?

    public init(share_home: Bool, idle_minutes: Int? = nil) {
        self.share_home = share_home
        self.idle_minutes = idle_minutes
    }

    public static let defaultIdleMinutes = 15

    /// The idle shutdown time in effect, in minutes (0: never).
    public var idleMinutes: Int { max(0, idle_minutes ?? Self.defaultIdleMinutes) }
}

extension VMSettings {
    /// A Docker host (os: docker in vm.yaml).
    public var isDocker: Bool { os == "docker" }
}

extension VMSettings {
    /// A macOS guest (os: macos in vm.yaml); everything else is a Linux/EFI guest.
    public var isMacOS: Bool { os == "macos" }
}
