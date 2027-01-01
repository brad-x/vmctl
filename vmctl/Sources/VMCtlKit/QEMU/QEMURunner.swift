import Foundation

/// Runs a QEMU VM, and stays with it until it ends: it starts the helpers and
/// then QEMU, waits, and stops the helpers. `vmctl start` does this in a
/// process of its own for each VM.
public final class QEMURunner {
    private let vm: QEMUVM
    private let showsWindow: Bool
    private let host: QEMUHost
    private var helpers: [Process] = []

    public init(vm: QEMUVM, showsWindow: Bool, host: QEMUHost = ThisComputer()) {
        self.vm = vm
        self.showsWindow = showsWindow
        self.host = host
    }

    /// Start the VM and return when it has ended.
    /// - report: called with things the user should know
    /// - onReady: called once the VM runs
    public func run(report: (String) -> Void, onReady: () -> Void = {}) throws {
        guard vm.state == .stopped else { throw VMCtlError.vmAlreadyRunning(vm.name) }

        var builder = try QEMUCommandBuilder(config: vm.config, directory: vm.directory,
                                             showsWindow: showsWindow, host: host)
        let command = try builder.build()
        command.warnings.forEach { report("Warning: \($0)") }
        report("Command: \(command.shellLine)")

        try writeVNCPassword(for: command)
        defer { stopHelpers() }
        for helper in try vm.helpers(for: command, on: host) {
            helpers.append(try helper.start())
        }

        let qemu = Process()
        qemu.executableURL = URL(fileURLWithPath: command.program)
        qemu.arguments = command.arguments
        qemu.environment = environment(for: command.program)
        qemu.standardInput = FileHandle.nullDevice
        disableAppNap(for: command.program)
        try qemu.run()

        while qemu.isRunning {
            if vm.answers {
                rememberBootOrder(command.bootOrder)
                onReady()
                break
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        qemu.waitUntilExit()
        if qemu.terminationReason == .uncaughtSignal {
            throw VMCtlError.qemuFailed(vm.name, "QEMU crashed (signal \(qemu.terminationStatus))")
        } else if qemu.terminationStatus != 0 {
            throw VMCtlError.qemuFailed(vm.name, "QEMU ended with status \(qemu.terminationStatus)")
        }
    }

    private func stopHelpers() {
        helpers.forEach { $0.end() }
        helpers.forEach { $0.waitUntilExit() }
        helpers = []
    }

    /// See QEMUBootOrder: UEFI has now saved the order it was given.
    private func rememberBootOrder(_ order: QEMUBootOrder) {
        let marker = vm.path(QEMUBootOrder.markerFile)
        switch order {
        case .disc: FileManager.default.createFile(atPath: marker, contents: nil)
        case .disksAgain: try? FileManager.default.removeItem(atPath: marker)
        case .firmwareDecides: break
        }
    }

    /// Only this user may read the file.
    private func writeVNCPassword(for command: QEMUCommand) throws {
        guard let file = command.vncPasswordFile, let password = vm.config.vncPassword else { return }
        try? FileManager.default.removeItem(atPath: file)
        guard FileManager.default.createFile(atPath: file, contents: Data(password.utf8),
                                             attributes: [.posixPermissions: 0o600]) else {
            throw VMCtlError.configError("cannot write \(file)")
        }
    }

    // MARK: Environment

    private func environment(for program: String) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        // For SDL windows: let the screen saver start, and scale smoothly
        environment["SDL_VIDEO_ALLOW_SCREENSAVER"] = "1"
        environment["SDL_RENDER_SCALE_QUALITY"] = "linear"
        guard host.isMac else { return environment }

        if host.isBundled(program) {
            environment.merge(BundledPrograms.environment) { ours, _ in ours }
        } else {
            environment["XDG_DATA_DIRS"] = dataDirectories(from: environment["XDG_DATA_DIRS"])
        }
        // On a Mac with several GPUs, QEMU's window and the guest's 3D have to
        // use the same one
        if let gpu = vm.config.gpu, !gpu.isEmpty, vm.config.uses3D {
            environment["ANGLE_PREFERRED_DEVICE"] = gpu
        }
        // The HybridHypervisor engine for PC guests, in QEMUs that have it
        if vm.config.usesHybridEngine == true, host.processor == "aarch64",
           vm.config.architectureName ?? "x86_64" == "x86_64" {
            environment["LC_HVDBT"] = "1"
            // The engine keeps the code it has translated for the next start.
            // Without this, all VMs would share one file and push out each
            // other's code. It can be set already, to "0" for no file.
            if environment["LC_HVDBT_AOT_CACHE"] == nil {
                environment["LC_HVDBT_AOT_CACHE"] = vm.path("translations.aot")
            }
        }
        return environment
    }

    /// The guest's Vulkan runs on MoltenVK, which is found through these
    /// folders. Some terminals leave out MacPorts' and Homebrew's.
    private func dataDirectories(from current: String?) -> String {
        let directories = (current ?? "/usr/local/share:/usr/share").split(separator: ":").map(String.init)
        let missing = ["/opt/local/share", "/opt/homebrew/share"].filter {
            host.fileExists($0) && !directories.contains($0)
        }
        return (missing + directories).joined(separator: ":")
    }

    /// macOS slows down apps whose windows can't be seen, and with QEMU also
    /// the guest. This is the setting of the program's own name.
    private func disableAppNap(for program: String) {
        #if os(macOS)
        let name = URL(fileURLWithPath: program).lastPathComponent
        UserDefaults(suiteName: name)?.set(true, forKey: "NSAppSleepDisabled")
        #endif
    }
}
