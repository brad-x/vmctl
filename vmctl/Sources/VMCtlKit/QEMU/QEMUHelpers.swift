import Foundation

/// A program that has to run beside QEMU, such as the TPM. QEMU connects to
/// its socket, so that must be there before QEMU starts.
struct QEMUHelper {
    let name: String
    let program: String
    let arguments: [String]
    let socket: String
    let log: String
    /// What to tell the user if it doesn't start
    var advice = ""

    /// Start it and wait for its socket.
    func start() throws -> Process {
        try? FileManager.default.removeItem(atPath: socket)     // from an earlier run

        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let output = try FileHandle.appending(to: log)
        process.standardOutput = output
        process.standardError = output
        try process.run()

        let deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: socket) {
            if !process.isRunning || Date() >= deadline {
                process.terminate()
                throw VMCtlError.configError("\(name) did not start: see \(log)\(advice)")
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return process
    }
}

extension FileHandle {
    /// Opens a log file at its end, and creates it if needed.
    static func appending(to path: String) throws -> FileHandle {
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        let file = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try file.seekToEnd()
        return file
    }
}

// MARK: - The helpers a VM needs

extension QEMUVM {
    func helpers(for command: QEMUCommand, on host: QEMUHost) throws -> [QEMUHelper] {
        var helpers = try command.networkHelpers.map { try vmnetHelper($0, on: host) }
        if config.tpm == true { helpers.append(try tpmHelper(on: host)) }
        for share in config.shares ?? [] where share.type == "virtiofs" {
            helpers.append(try virtiofsHelper(share, on: host))
        }
        return helpers
    }

    private func vmnetHelper(_ network: QEMUNetworkHelper, on host: QEMUHost) throws -> QEMUHelper {
        guard let program = host.vmnetHelper else {
            throw VMCtlError.configError("vmnet-helper not found")
        }
        // QEMU makes this one, and can't if it's still there
        try? FileManager.default.removeItem(atPath: network.clientSocket)

        let options = ["--socket", network.socket] + network.options
        let log = network.socket.replacingOccurrences(of: ".sock", with: ".log")
        guard host.vmnetHelperNeedsRoot else {
            return QEMUHelper(name: "vmnet-helper", program: program, arguments: options,
                              socket: network.socket, log: log)
        }
        // -n: fail rather than wait for a password that nobody can type
        return QEMUHelper(name: "vmnet-helper", program: "/usr/bin/sudo",
                          arguments: ["-n", program] + options,
                          socket: network.socket, log: log,
                          advice: "\nOn this version of macOS it needs sudo without a password, "
                              + "for example with this line in /etc/sudoers.d/vmnet-helper:\n"
                              + "  %staff ALL=(root) NOPASSWD: \(program)")
    }

    /// swtpm, a TPM in software. It keeps the VM's keys in the tpm folder.
    private func tpmHelper(on host: QEMUHost) throws -> QEMUHelper {
        guard let program = host.findProgram("swtpm") else {
            throw VMCtlError.configError("the VM has a TPM, which needs swtpm: install it")
        }
        try FileManager.default.createDirectory(atPath: path("tpm"), withIntermediateDirectories: true)
        let socket = path("tpm/swtpm-socket")
        return QEMUHelper(name: "swtpm", program: program,
                          arguments: ["socket", "--tpm2", "--tpmstate", "dir=\(path("tpm"))",
                                      "--ctrl", "type=unixio,path=\(socket)"],
                          socket: socket, log: path("swtpm.log"))
    }

    /// virtiofsd gives the guest access to a folder. Linux only.
    private func virtiofsHelper(_ share: QEMUShare, on host: QEMUHost) throws -> QEMUHelper {
        let places = ["/usr/libexec/virtiofsd", "/usr/lib/qemu/virtiofsd",
                      "/usr/lib/virtiofsd", "/usr/local/libexec/virtiofsd"]
        guard let program = share.virtiofsd ?? host.findProgram("virtiofsd")
                ?? places.first(where: host.fileExists) else {
            throw VMCtlError.configError("virtiofs shares need virtiofsd: install it")
        }
        let socket = path("virtiofs-\(share.tag).sock")
        // Its sandbox needs more rights than a user has
        var arguments = ["--socket-path", socket, "--shared-dir", share.path, "--sandbox", "none"]
        if share.readOnly == true { arguments.append("--readonly") }
        // The guest's user owns the files of the user who runs vmctl
        if let guest = share.guestUserID {
            arguments += ["--translate-uid", "map:\(guest):\(share.hostUserID ?? Int(getuid())):1"]
        }
        if let guest = share.guestGroupID {
            arguments += ["--translate-gid", "map:\(guest):\(share.hostGroupID ?? Int(getgid())):1"]
        }
        if share.extendedAttributes == true {
            arguments.append("--xattr")
            if let map = share.extendedAttributeMap { arguments.append("--xattrmap=\(map)") }
        }
        return QEMUHelper(name: "virtiofsd", program: program, arguments: arguments,
                          socket: socket, log: path("virtiofsd-\(share.tag).log"))
    }
}
