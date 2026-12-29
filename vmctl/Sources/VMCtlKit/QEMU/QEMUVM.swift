import Foundation

/// A QEMU VM: its settings, whether it runs, and how to stop it. QEMURunner
/// starts it.
public struct QEMUVM: Equatable {
    /// Its path below ~/.vmctl: "Linux/Gentoo"
    public let name: String
    public let directory: URL
    public let config: QEMUConfig

    public enum State: Equatable {
        case stopped
        case running(pid: Int)
        /// The guest is off and QEMU is finishing, which can take a while
        case shuttingDown(pid: Int)
    }

    func path(_ file: String) -> String {
        directory.appendingPathComponent(file).path
    }

    /// The MAC address that the guest has on a network
    public func macAddress(of network: QEMUNetwork) -> String {
        (try? config.architecture())?.macAddressInGuest(for: network.mac) ?? network.mac
    }

    // MARK: State

    public var state: State {
        guard let pid = pidOfQEMU else { return .stopped }
        // The first thing QEMU does when it ends is to remove its sockets
        let answers = FileManager.default.fileExists(atPath: path("qmp.sock"))
        return answers ? .running(pid: pid) : .shuttingDown(pid: pid)
    }

    public var isRunning: Bool {
        if case .running = state { return true }
        return false
    }

    /// Whether QEMU answers. It does once all devices are ready, a little
    /// later than its process and its socket are there.
    public var answers: Bool {
        guard isRunning, let client = try? QMPClient(socket: path("qmp.sock"), timeout: 2) else {
            return false
        }
        return (try? client.run("query-status")) != nil
    }

    /// QEMU locks its PID file for as long as it lives, and the system knows
    /// whose lock it is. A file left behind by a crash has none.
    private var pidOfQEMU: Int? {
        guard let file = FileHandle(forReadingAtPath: path("vm.pid")) else { return nil }
        defer { try? file.close() }
        var lock = flock()
        lock.l_type = Int16(F_WRLCK)
        lock.l_whence = Int16(SEEK_SET)
        guard fcntl(file.fileDescriptor, F_GETLK, &lock) == 0, lock.l_type != Int16(F_UNLCK) else {
            return nil
        }
        return Int(lock.l_pid)
    }

    // MARK: Stopping

    /// Press the power button and wait for the guest to shut down. One that
    /// doesn't in time is turned off. Returns whether it shut down by itself.
    @discardableResult
    public func stop(timeout: TimeInterval = 120) throws -> Bool {
        try pressPowerButton()
        if waitUntilStopped(timeout: timeout) { return true }
        try turnOff()
        return false
    }

    public func pressPowerButton() throws { try send("system_powerdown") }

    /// Like pulling the plug. A QEMU that hangs is ended from outside.
    /// - patience: how many seconds it gets to answer
    public func turnOff(patience: Int = 5) throws {
        guard case .running(let pid) = state else { throw VMCtlError.vmNotRunning(name) }
        do {
            try QMPClient(socket: path("qmp.sock"), timeout: patience).run("quit")
        } catch QMPClient.Failure.shuttingDown {
            // It was on its way out already, or "quit" was that quick
        } catch QMPClient.Failure.noAnswer {
            kill(pid_t(pid), SIGKILL)
            // It couldn't do this itself, which says that it's off
            try? FileManager.default.removeItem(atPath: path("qmp.sock"))
        }
    }

    /// Like the reset button
    public func reset() throws { try send("system_reset") }

    /// Wait until the guest is off. QEMU itself may still be finishing.
    public func waitUntilStopped(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while isRunning {
            if Date() >= deadline { return false }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return true
    }

    private func send(_ command: String) throws {
        guard isRunning else { throw VMCtlError.vmNotRunning(name) }
        do {
            try QMPClient(socket: path("qmp.sock")).run(command)
        } catch QMPClient.Failure.shuttingDown {
            // It was on its way out already, or "quit" was that quick
        }
    }
}

// MARK: - Finding VMs

extension VMCtl {
    /// All QEMU VMs with a vm.yml that can be read
    public func qemuVMs() -> [QEMUVM] {
        Self.scan().qemuVMs.compactMap { try? loadQEMUVM(in: $0) }
    }

    /// A QEMU VM by its path ("Linux/Gentoo"), or by its name alone if no
    /// other VM is called that. nil if there is none.
    public func findQEMUVM(_ name: String) throws -> QEMUVM? {
        let directories = Self.scan().qemuVMs
        if let exact = directories.first(where: { Self.qemuName(of: $0) == name }) {
            return try loadQEMUVM(in: exact)
        }
        if (try? resolveVMDir(name)) != nil { return nil }      // a Virtualization VM
        let matches = directories.filter { $0.lastPathComponent == name }
        guard matches.count < 2 else {
            let names = matches.map(Self.qemuName).joined(separator: ", ")
            throw VMCtlError.configError("several VMs are called \(name): \(names)")
        }
        return try matches.first.map(loadQEMUVM)
    }

    private func loadQEMUVM(in directory: URL) throws -> QEMUVM {
        let name = Self.qemuName(of: directory)
        return QEMUVM(name: name, directory: directory, config: try loadQEMUConfig(name))
    }

    private static func qemuName(of directory: URL) -> String {
        let leaf = directory.lastPathComponent
        return folder(of: directory).map { "\($0)/\(leaf)" } ?? leaf
    }
}
