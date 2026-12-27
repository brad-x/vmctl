import Foundation

// Creating, changing and moving QEMU VMs

extension VMCtl {
    /// Create a QEMU VM.
    /// - name: its path below ~/.vmctl ("Linux/Gentoo"); the folder is made if
    ///   it isn't there
    /// - report: called with things the user should know
    @discardableResult
    public func createQEMUVM(_ name: String, _ settings: QEMUSettings, host: QEMUHost = ThisComputer(),
                             report: @escaping (String) -> Void) throws -> QEMUVM {
        try Self.checkPath(name)
        try settings.check()
        let directory = Self.vmctlHome.appendingPathComponent(name)
        // The directory itself may exist, with disks to use
        guard !Self.isVM(directory) else { throw VMCtlError.vmAlreadyExists(name) }
        if let outer = Self.outerVM(of: name) {
            throw VMCtlError.configError("\(outer) is a VM, not a folder")
        }

        var settings = settings
        let architecture = settings.architecture ?? QEMUArchitecture(rawValue: host.processor) ?? .x86
        settings.architecture = architecture
        if architecture == .x86 || architecture == .arm {
            settings.firmwareType = settings.firmwareType ?? "efi"
        }
        settings.disks = settings.disks ?? []
        settings.networks = settings.networks ?? []
        try architecture.checkNumber(of: settings.networks ?? [])

        let isNew = !FileManager.default.fileExists(atPath: directory.path)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let files = QEMUVMFiles(directory: directory, host: host, report: report)
            try files.createDisks(settings.disks ?? [], existing: [])
            try files.createFirmwareSettings(for: architecture, settings)

            var file = QEMUConfigFile(newIn: directory)
            file.set(.uuid, to: .text(UUID().uuidString.lowercased()))
            file.set(.vncDisplay, to: .number(freeVNCDisplay()))
            settings.write(to: &file)
            try file.save()
        } catch {
            // Don't leave half a VM behind
            if isNew { try? FileManager.default.removeItem(at: directory) }
            throw error
        }
        return QEMUVM(name: name, directory: directory, config: try loadQEMUConfig(name))
    }

    /// The number of a VNC display that no other VM has; any if all are taken
    private func freeVNCDisplay() -> Int {
        let used = Set(qemuVMs().compactMap { $0.config.vncDisplay.flatMap { Int($0) } })
        return (0...99).filter { !used.contains($0) }.randomElement() ?? Int.random(in: 0...99)
    }
}

extension QEMUVM {
    /// Change a stopped VM's settings.
    /// - evenIfRunning: change them for the next start
    public func change(_ settings: QEMUSettings, evenIfRunning: Bool = false,
                       host: QEMUHost = ThisComputer(), report: @escaping (String) -> Void) throws {
        try checkStopped(unless: evenIfRunning, to: "change it")
        try settings.check()
        let architecture = try settings.architecture ?? config.architecture()
        try architecture.checkNumber(of: settings.networks ?? config.networks ?? [])

        let files = QEMUVMFiles(directory: directory, host: host, report: report)
        if let disks = settings.disks {
            let existing = config.disks ?? []
            try files.createDisks(disks, existing: existing)
            for name in existing where !disks.contains(where: { $0.name == name }) {
                report("\(name) isn't one of its disks any more; the file stays in \(directory.path)")
            }
        }

        let hasUEFI = (settings.firmwareType ?? config.firmwareType ?? "efi") == "efi"
        let secureBoot = settings.secureBoot ?? config.secureBoot ?? false
        if let file = settings.firmwareSettingsFile {
            try files.copyFirmwareSettings(from: file, replace: false)
        } else if secureBoot != (config.secureBoot ?? false), hasUEFI {
            // The settings file is where the keys for Secure Boot are
            try files.switchFirmwareSettings(for: architecture, secureBoot: secureBoot)
        }

        var file = try QEMUConfigFile(in: directory)
        settings.write(to: &file)
        try file.save()
    }

    /// Move a stopped VM to another path below ~/.vmctl, which can be another
    /// name, another folder or both.
    public func move(to newName: String) throws {
        try checkStopped(to: "move it")
        try VMCtl.checkPath(newName)
        if let outer = VMCtl.outerVM(of: newName) {
            throw VMCtlError.configError("\(outer) is a VM, not a folder")
        }
        try VMCtl.moveDirectory(name, to: newName)
        // From qemuctl. The name is where the VM is.
        var file = try QEMUConfigFile(in: VMCtl.vmctlHome.appendingPathComponent(newName))
        file.remove("NAME")
        try file.save()
    }

    private func checkStopped(unless allowed: Bool = false, to purpose: String) throws {
        guard state == .stopped || allowed else {
            throw VMCtlError.configError("\(name) is running: stop it first to \(purpose)")
        }
    }
}

// MARK: - Files

/// Makes the files in a VM's directory, besides vm.yml.
private struct QEMUVMFiles {
    let directory: URL
    let host: QEMUHost
    let report: (String) -> Void

    private func path(_ file: String) -> String { directory.appendingPathComponent(file).path }

    private func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

    // MARK: Disks

    /// - existing: disks that the VM has already
    func createDisks(_ disks: [QEMUDisk], existing: [String]) throws {
        let new = disks.filter { !existing.contains($0.name) }
        if let disk = new.first(where: { $0.size == nil && !exists(file(of: $0)) }) {
            throw VMCtlError.configError("\(disk.name) is a new disk and needs a size")
        }
        for disk in new {
            if exists(file(of: disk)) {
                report("\(disk.name) exists already and is used as it is")
            } else if let size = disk.size {
                try runQEMUImg(["create", "-f", "qcow2", file(of: disk), size])
            }
        }
    }

    private func file(of disk: QEMUDisk) -> String {
        disk.name.hasPrefix("/") ? disk.name : path(disk.name)
    }

    // MARK: Firmware settings

    func createFirmwareSettings(for architecture: QEMUArchitecture, _ settings: QEMUSettings) throws {
        switch architecture {
        case .x86, .arm:
            guard settings.firmwareType == "efi" || architecture == .arm else { return }
            if let file = settings.firmwareSettingsFile {
                try copyFirmwareSettings(from: file, replace: false)
            } else if let file = emptySettings(for: architecture, secureBoot: settings.secureBoot ?? false) {
                try copyFirmwareSettings(from: file, replace: false)
            } else {
                report("Warning: found no file with empty UEFI settings: is QEMU installed?")
            }
        case .m68k:
            // Where a Mac keeps its settings: 256 bytes, in the smallest
            // image that QEMU can use
            guard !exists(path("pram.img")) else { return }
            try Data(count: 512).write(to: directory.appendingPathComponent("pram.img"))
        case .powerPC:
            break
        }
    }

    func switchFirmwareSettings(for architecture: QEMUArchitecture, secureBoot: Bool) throws {
        guard architecture == .x86 || architecture == .arm,
              let file = emptySettings(for: architecture, secureBoot: secureBoot) else { return }
        try copyFirmwareSettings(from: file, replace: true)
    }

    private func emptySettings(for architecture: QEMUArchitecture, secureBoot: Bool) -> String? {
        let firmware = QEMUFirmware(architecture: architecture, host: host)
        if secureBoot {
            if let file = firmware.secureSettingsFile { return file }
            report("Warning: found no UEFI settings with the keys for Secure Boot. It stays off "
                + "until you add keys in the VM's firmware menu.")
        }
        return firmware.settingsFile
    }

    /// - replace: keep the old file as efi_vars.fd.bak; otherwise an existing
    ///   one stays
    func copyFirmwareSettings(from source: String, replace: Bool) throws {
        // The file itself, where the path is a link to it
        let source = URL(fileURLWithPath: NSString(string: source).expandingTildeInPath)
            .resolvingSymlinksInPath().path
        guard let start = FileHandle(forReadingAtPath: source)?.readData(ofLength: 4) else {
            throw VMCtlError.configError("cannot read \(source)")
        }
        let target = path("efi_vars.fd")
        if exists(target) {
            guard replace else {
                report("efi_vars.fd exists already and stays as it is")
                return
            }
            guard rename(target, target + ".bak") == 0 else {
                throw VMCtlError.configError("cannot rename \(target)")
            }
            report("The UEFI settings are new, with new boot entries. The old ones are in efi_vars.fd.bak")
        }
        // QEMU needs a plain image, and UTM's are qcow2
        if start == Data("QFI".utf8) + [0xfb] {
            try runQEMUImg(["convert", "-O", "raw", source, target])
        } else {
            try FileManager.default.copyItem(atPath: source, toPath: target)
            // The original may be read-only
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: target)
        }
    }

    private func runQEMUImg(_ arguments: [String]) throws {
        guard let program = host.findProgram("qemu-img") else {
            throw VMCtlError.configError("qemu-img not found: install QEMU, or add it to the PATH")
        }
        let process = Process(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        try process.run()
        let message = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw VMCtlError.configError(String(decoding: message, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}
