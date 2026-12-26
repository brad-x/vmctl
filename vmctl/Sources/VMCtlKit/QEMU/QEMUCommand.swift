import Foundation

/// How to start a VM's QEMU: the program, its arguments, and what has to be
/// running or in place before it.
public struct QEMUCommand {
    public var program: String
    public var arguments: [String]
    /// vmnet-helpers to start first, one for each network on a Mac
    public var networkHelpers: [QEMUNetworkHelper]
    /// The file QEMU reads the VNC password from, if there is one
    public var vncPasswordFile: String?
    /// The order it gives the boot devices
    public var bootOrder: QEMUBootOrder
    /// Things the user should know, such as a missing disc
    public var warnings: [String]

    /// The command as it could be pasted into a shell
    public var shellLine: String {
        ([program] + arguments).map(ShellWords.quote).joined(separator: " ")
    }
}

/// Builds the QEMU command for a VM.
///
/// This file holds the order of the steps and the settings that all VMs have.
/// The rest is in extensions: QEMUMachines (what kind of computer it is),
/// QEMUDrives, QEMUNetworks and QEMUDisplay.
public struct QEMUCommandBuilder {
    let config: QEMUConfig
    let architecture: QEMUArchitecture
    /// The VM's directory
    let directory: URL
    /// In a window on this computer, rather than over VNC
    let showsWindow: Bool
    let host: QEMUHost
    let program: String
    let bootOrder: QEMUBootOrder

    var arguments = QEMUArguments()
    var networkHelpers: [QEMUNetworkHelper] = []
    var vncPasswordFile: String?
    var warnings: [String] = []

    public init(config: QEMUConfig, directory: URL, showsWindow: Bool,
                host: QEMUHost = ThisComputer()) throws {
        self.config = config
        self.directory = directory
        self.showsWindow = showsWindow
        self.host = host
        architecture = try config.architecture()
        bootOrder = QEMUBootOrder(for: config, architecture: architecture, in: directory)

        let programName = "qemu-system-\(architecture.rawValue)"
        guard let program = config.customBinary ?? host.findProgram(programName) else {
            throw VMCtlError.configError("\(programName) not found: install QEMU, or add it to the PATH")
        }
        self.program = program
    }

    /// The order matters where devices take the next free slot: a guest
    /// notices when one of its devices moves.
    public mutating func build() throws -> QEMUCommand {
        arguments.add("-name", config.name)
        try addMachine()
        addMemory()
        addDisks()
        addPhysicalDisks()
        addOpticalDrives(besidesFirst: true)
        try addNetworks()
        try addShares()
        addAudioOutput()
        addDisplay()
        addControlChannels()
        for argument in config.customArguments ?? [] {
            try arguments.addShellWords(argument)
        }
        return QEMUCommand(program: program, arguments: arguments.list,
                           networkHelpers: networkHelpers, vncPasswordFile: vncPasswordFile,
                           bootOrder: bootOrder, warnings: warnings)
    }

    /// The full path of a file in the VM's directory
    func path(_ file: String) -> String {
        directory.appendingPathComponent(file).path
    }

    // MARK: Memory

    private mutating func addMemory() {
        if let size = config.memorySize {
            arguments.add("-m", size)
        }
    }

    // MARK: Shared folders

    private mutating func addShares() throws {
        let shares = config.shares ?? []
        if shares.contains(where: { $0.type == "virtiofs" }) {
            try addSharedMemory()
        }
        for (number, share) in shares.enumerated() {
            switch share.type ?? "9p" {
            case "9p":
                var folder = "local,id=fsdev\(number),path=\(share.path.asQEMUValue)"
                folder += ",security_model=\(share.securityModel ?? "mapped-xattr")"
                if share.readOnly == true { folder += ",readonly=on" }
                arguments.add("-fsdev", folder)
                arguments.addDevice("virtio-9p-pci,fsdev=fsdev\(number),mount_tag=\(share.tag)")
            case "virtiofs":
                // Served by a virtiofsd process, over this socket
                let socket = path("virtiofs-\(share.tag).sock").asQEMUValue
                arguments.add("-chardev", "socket,id=charfs\(number),path=\(socket)")
                arguments.addDevice("vhost-user-fs-pci,chardev=charfs\(number),tag=\(share.tag)")
            default:
                throw VMCtlError.configError("unknown share type: \(share.type ?? "")")
            }
        }
    }

    /// virtiofsd works on the guest's memory directly, so all of it has to be
    /// memory that two processes can share.
    private mutating func addSharedMemory() throws {
        guard !host.isMac else {
            throw VMCtlError.configError("virtiofs shares need a Linux host: use 9p")
        }
        guard var size = config.memorySize else {
            throw VMCtlError.configError("virtiofs shares need the VM's memory size to be set")
        }
        // A plain number means MB for -m, but bytes here
        if Int(size) != nil { size += "M" }
        arguments.add("-object", "memory-backend-memfd,id=mem,size=\(size),share=on")
        arguments.add("-numa", "node,memdev=mem")
    }

    // MARK: Control

    /// How vmctl talks to the running QEMU, and finds it.
    private mutating func addControlChannels() {
        arguments.add("-pidfile", path("vm.pid"))
        arguments.add("-monitor", "unix:\(path("monitor.sock").asQEMUValue),server,nowait")
        arguments.add("-qmp", "unix:\(path("qmp.sock").asQEMUValue),server,nowait")
        arguments.add("-uuid", config.uuid)
    }
}
