import Foundation
import ArgumentParser
import VMCtlKit

// Creating, changing and moving VMs, on every platform and for all kinds of
// VM. Only macOS has Virtualization.framework VMs, and the options that are
// just for them.

struct Create: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Create a new VM")

    @Argument(help: "VM name. A QEMU VM's can have a folder: Linux/Gentoo")
    var name: String

    @Flag(help: "Run it with QEMU (always on Linux)")
    var qemu = false

    @Option(help: "Number of CPUs (default: 4; ppc and m68k: 1)")
    var cpus: Int?

    @Option(help: "Memory size, e.g. 4G, 512M (default: 4G)")
    var memory: String?

    @Option(help: "Disk size, e.g. 64G (default: 64G). For several disks in a QEMU VM: NAME:SIZE (repeatable)")
    var disk: [String] = []

    @Option(help: """
        Optical drive: a disc image, path=<file>,boot=on to boot from it, "empty" for an empty drive, \
        or "none" for no drives (repeatable; default: one empty drive)
        """)
    var cdrom: [String] = []

    @Option(parsing: .upToNextOption, help: ArgumentHelp(
        "Network (repeatable; default: one shared network)",
        discussion: """
            QEMU VMs: mode=shared,subnet=10.40.0.0/24 or mode=bridged,bridge=en0, both with [,mac=…], \
            or none
            Virtualization VMs: name=eth0,mode=shared,start=…,end=…,mask=… or \
            name=eth0,mode=bridged,interface=en0
            """))
    var network: [String] = []

    @OptionGroup(title: "QEMU VMs")
    var qemuOptions: QEMUOptions

    #if os(macOS)
    @OptionGroup(title: "Virtualization VMs")
    var virtualizationOptions: VirtualizationCreateOptions
    #endif

    func run() throws {
        #if os(macOS)
        guard qemu else {
            guard qemuOptions.isEmpty else {
                throw ValidationError("The options for QEMU VMs need --qemu")
            }
            try VirtualizationCreate(name: name, cpus: cpus ?? 4, memory: memory ?? "4G", disks: disk,
                                     networks: network, cdroms: cdrom, options: virtualizationOptions).run()
            return
        }
        guard virtualizationOptions.isEmpty else {
            throw ValidationError("--qemu can't be combined with the options for Virtualization VMs")
        }
        #endif
        try createQEMUVM()
    }

    private func createQEMUVM() throws {
        var settings = try qemuOptions.settings()
        settings.cpuTopology = settings.cpuTopology
            ?? String(cpus ?? settings.architecture?.maximumCPUs ?? 4)
        settings.memorySize = memory ?? "4G"
        settings.opticalDrives = try parseDrives(cdrom)
        settings.networks = try QEMUNetwork.list(from: network.isEmpty
            ? ["mode=shared,subnet=10.0.2.0/24"] : network)
        // One disk needs no name
        if disk.count < 2, !(disk.first ?? "").contains(where: { ":=".contains($0) }) {
            settings.disks = [QEMUDisk(name: "root", size: disk.first ?? "64G")]
        } else {
            settings.disks = try disk.map(QEMUDisk.init(spec:))
        }
        let vm = try VMCtl().createQEMUVM(name, settings) { print($0) }
        print("VM '\(vm.name)' created in \(vm.directory.path)")
        print("Start with: vmctl start \(shellQuoted(vm.name))")
    }
}

struct SetCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "set",
        abstract: "Change a stopped VM's settings",
        discussion: "Virtualization VMs: --cpus and --memory, and the options for Docker hosts.",
        aliases: ["edit"])

    @Argument(help: "VM name")
    var name: String

    @Option(help: "Number of CPUs")
    var cpus: Int?

    @Option(help: "Memory size, e.g. 4G, 512M")
    var memory: String?

    @Option(help: """
        QEMU VMs: NAME, or NAME:SIZE for a new one (repeatable; replaces the list of disks, but deletes no \
        files). Docker hosts: size of the /var/lib/docker disk, e.g. 128G (it can only grow)
        """)
    var disk: [String] = []

    @OptionGroup(title: "QEMU VMs")
    var qemuOptions: QEMUOptions

    @Option(help: ArgumentHelp(
        "QEMU VMs: optical drive, as for create (repeatable; replaces the list). See also attach"))
    var cdrom: [String] = []

    @Option(help: "QEMU VMs: network, as for create (repeatable; replaces the list)")
    var network: [String] = []

    @Flag(help: "QEMU VMs: change them while it runs, for the next start")
    var force = false

    #if os(macOS)
    @OptionGroup(title: "Docker hosts")
    var dockerOptions: DockerSetOptions
    #endif

    func run() throws {
        if let cpus, cpus < 1 { throw ValidationError("--cpus must be at least 1") }
        if let vm = try VMCtl().findQEMUVM(name) {
            #if os(macOS)
            guard dockerOptions.isEmpty else {
                throw ValidationError("--home-share and --idle-minutes are for Docker hosts")
            }
            #endif
            try change(vm)
            return
        }
        #if os(macOS)
        _ = try VMCtl().resolveVMDir(name)      // or it isn't there at all
        guard qemuOptions.isEmpty, cdrom.isEmpty, network.isEmpty, !force else {
            throw ValidationError("For Virtualization VMs, set has --cpus and --memory. See attach for discs")
        }
        guard disk.count < 2 else { throw ValidationError("Give --disk once") }
        try changeVirtualizationVM(name, cpus: cpus, memory: memory, disk: disk.first, dockerOptions)
        #else
        throw VMCtlError.vmNotFound(name)
        #endif
    }

    private func change(_ vm: QEMUVM) throws {
        guard cpus != nil || memory != nil || !disk.isEmpty || !cdrom.isEmpty || !network.isEmpty
                || !qemuOptions.isEmpty else { throw ValidationError("Nothing to change") }
        var settings = try qemuOptions.settings()
        settings.cpuTopology = settings.cpuTopology ?? cpus.map(String.init)
        settings.memorySize = memory
        if !disk.isEmpty { settings.disks = try disk.map(QEMUDisk.init(spec:)) }
        settings.opticalDrives = try parseDrives(cdrom)
        if !network.isEmpty {
            settings.networks = try QEMUNetwork.list(from: network, existing: vm.config.networks ?? [])
        }
        try vm.change(settings, evenIfRunning: force) { print($0) }
        print("\(vm.name) updated" + (vm.isRunning ? ", for the next start" : ""))
    }
}

struct Move: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Move or rename a stopped VM",
        discussion: "vmctl move Gentoo Old/Gentoo puts it into the folder Old.")

    @Argument(help: "VM name")
    var name: String

    @Argument(help: "Its new name, with the folder it goes into")
    var newName: String

    func run() throws {
        if let vm = try VMCtl().findQEMUVM(name) {
            try vm.move(to: newName)
        } else {
            #if os(macOS)
            try moveVirtualizationVM(name, to: newName)
            #else
            throw VMCtlError.vmNotFound(name)
            #endif
        }
        print("\(name) is now \(newName)")
    }
}

/// The values of --cdrom; nil if there are none
func parseDrives(_ specs: [String]) throws -> [OpticalDriveConfig]? {
    if specs.isEmpty { return nil }
    if specs == ["none"] { return [] }
    let drives = try specs.map { try VMCtl.parseCDROM($0) }
    try drives.checkAll()
    return drives
}

// MARK: - What to choose from

struct Options: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "List the CPU models, graphics devices and GPUs for QEMU VMs, as JSON")

    @Argument(help: "VM to list them for")
    var name: String?

    @Option(help: "Without a VM: processor architecture (default: this computer's)")
    var architecture: QEMUArchitecture?

    func run() throws {
        let vm = try name.map(findQEMUVM)
        let architecture = try vm?.config.architecture() ?? architecture
            ?? QEMUArchitecture(rawValue: ThisComputer().processor) ?? .x86
        try printJSON(QEMUChoices(for: architecture, program: vm?.config.customBinary))
    }
}

func printJSON<Value: Encodable>(_ value: Value) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    print(String(decoding: try encoder.encode(value), as: UTF8.self))
}
