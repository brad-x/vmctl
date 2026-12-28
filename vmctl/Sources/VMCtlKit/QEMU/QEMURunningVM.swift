import Foundation

// Things to do with a running QEMU VM, besides stopping it and changing discs.

extension QEMUVM {
    /// Save what the VM's screen shows as a PNG.
    public func saveScreenshot(to file: URL) throws {
        try withQEMU { qemu in
            _ = try qemu.run("screendump", ["filename": file.path, "format": "png"])
        }
    }

    /// The socket where a window of vmctl's own gets the screen, if QEMU was
    /// started for one
    public var displaySocket: String? {
        let socket = path(QEMUCommandBuilder.displaySocket)
        return isRunning && FileManager.default.fileExists(atPath: socket) ? socket : nil
    }

    // MARK: Network cables

    /// Plug a network interface's cable in or out. This isn't saved: after the
    /// next start all are connected.
    /// - number: its place in the settings' list, from 0
    public func setLink(ofNetwork number: Int, up: Bool) throws {
        let networks = config.networks ?? []
        guard networks.indices.contains(number), networks[number].mode != "none" else {
            throw VMCtlError.configError("\(name) has no network interface \(number)")
        }
        try withQEMU { qemu in
            _ = try qemu.run("set_link", ["name": "net\(number)", "up": up])
        }
        var disconnected = Set(disconnectedNetworks)
        if up { disconnected.remove(number) } else { disconnected.insert(number) }
        try rememberDisconnected(disconnected.sorted())
    }

    /// The numbers of the interfaces whose cable is out
    public var disconnectedNetworks: [Int] {
        guard case .running(let pid) = state,
              let data = FileManager.default.contents(atPath: path(LinkState.file)),
              let saved = try? JSONDecoder().decode(LinkState.self, from: data),
              saved.pid == pid else { return [] }
        return saved.down
    }

    /// QEMU doesn't tell whether a cable is in, so we write it down. The
    /// process ID shows whether that was in this run of the VM.
    private struct LinkState: Codable {
        static let file = "link-state.json"
        var pid: Int
        var down: [Int]
    }

    private func rememberDisconnected(_ numbers: [Int]) throws {
        guard case .running(let pid) = state else { return }
        let data = try JSONEncoder().encode(LinkState(pid: pid, down: numbers))
        try data.write(to: directory.appendingPathComponent(LinkState.file), options: .atomic)
    }

    private func withQEMU(_ action: (QMPClient) throws -> Void) throws {
        guard isRunning else { throw VMCtlError.vmNotRunning(name) }
        do {
            try action(QMPClient(socket: path("qmp.sock")))
        } catch QMPClient.Failure.shuttingDown {
            throw VMCtlError.vmNotRunning(name)
        }
    }
}
