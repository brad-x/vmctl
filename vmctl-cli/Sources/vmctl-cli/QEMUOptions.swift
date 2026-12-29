import Foundation
import ArgumentParser
import VMCtlKit

extension QEMUArchitecture: ExpressibleByArgument {}

/// The options that `create` and `set` have for QEMU VMs only. What isn't
/// given stays as it is.
struct QEMUOptions: ParsableArguments {
    @Option(help: "Processor architecture (new VMs: this computer's)")
    var architecture: QEMUArchitecture?

    @Option(help: "Full path of a QEMU program to use instead of vmctl's own; \"\" for vmctl's. One without vmctl's display opens a window itself, or is shown over VNC")
    var qemuProgram: String?

    @Option(help: "CPU model (see options); \"\" for the default")
    var cpuModel: String?

    @Option(help: "Instead of --cpus, all of QEMU's -smp: cpus=8,sockets=1,cores=8,threads=1")
    var cpuTopology: String?

    @Option(help: "efi (default) or bios")
    var firmware: String?

    @Option(help: "UEFI firmware to use instead of QEMU's")
    var firmwareFile: String?

    @Option(help: "UEFI settings to start with, a file to copy")
    var firmwareSettings: String?

    @Flag(inversion: .prefixedNo,
          help: "UEFI Secure Boot, with Microsoft's keys. Switching it replaces the UEFI settings (the old ones stay as efi_vars.fd.bak)")
    var secureBoot: Bool?

    @Flag(inversion: .prefixedNo, help: "TPM 2.0 (needs swtpm)")
    var tpm: Bool?

    @Option(help: "What the guest takes its clock for: utc (default; Linux, BSD) or localtime (Windows, classic Mac OS)")
    var clock: String?

    @Option(help: "Graphics device (see options); \"\" for the default")
    var graphics: String?

    @Option(help: "macOS: use the GPU with this in its name for 3D; \"\" for any")
    var gpu: String?

    @Option(help: "QEMU's -display for windows; \"\" for the default. On a Mac, the kind of window depends on the QEMU program")
    var display: String?

    @Flag(inversion: .prefixedNo,
          help: "x86 VMs on Apple silicon: run them with the HybridHypervisor engine (qemu-hvdbt)")
    var hvdbt: Bool?

    @Option(help: "1.1 (old guests), 2.0 (default) or 3.0 (fastest, but the guest needs a driver)")
    var usbVersion: String?

    @Flag(inversion: .prefixedNo,
          help: "Point like a tablet rather than a mouse, so the pointer isn't captured. For Windows and newer Linux")
    var usbTablet: Bool?

    @Flag(inversion: .prefixedNo,
          help: "macOS: share the clipboard while the VM's window in the app is in front (default: on)")
    var clipboard: Bool?

    @Option(help: ArgumentHelp(
        "Folder of this computer to share (repeatable), or none",
        discussion: """
            tag=home,path=/Users/me[,readonly=on][,security_model=mapped-xattr]
            Linux also has type=virtiofs, with [,guest_uid=1000,guest_gid=1000] for the \
            guest's user who owns the files, [,host_uid=…,host_gid=…] and \
            [,xattr=on[,xattrmap=…]], which macOS guests need.
            """))
    var share: [String] = []

    /// The settings from these options, for others to be added
    func settings() throws -> QEMUSettings {
        var settings = QEMUSettings()
        settings.architecture = architecture
        settings.program = qemuProgram.map { NSString(string: $0).expandingTildeInPath }
        settings.cpuType = cpuModel
        settings.cpuTopology = cpuTopology
        settings.firmwareType = firmware
        settings.customFirmwarePath = firmwareFile
        settings.firmwareSettingsFile = firmwareSettings
        settings.secureBoot = secureBoot
        settings.tpm = tpm
        settings.clock = clock
        settings.graphicsDevice = graphics
        settings.gpu = gpu
        settings.displayType = display
        settings.usesHybridEngine = hvdbt
        settings.usbVersion = usbVersion
        settings.usbTablet = usbTablet
        settings.sharedClipboard = clipboard
        settings.shares = share.isEmpty ? nil : try QEMUShare.list(from: share)
        return settings
    }

    var isEmpty: Bool {
        let given: [Any?] = [architecture, qemuProgram, cpuModel, cpuTopology, firmware, firmwareFile, firmwareSettings,
                             secureBoot, tpm, clock, graphics, gpu, display, hvdbt, usbVersion, usbTablet, clipboard]
        return given.allSatisfy { $0 == nil } && share.isEmpty
    }
}
