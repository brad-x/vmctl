import Foundation
import Virtualization

// MARK: - Running VM

/// Tracks an in-process VZVirtualMachine and its associated vmnet-helper processes.
public class RunningVM: NSObject, VZVirtualMachineDelegate {
    public let machine: VZVirtualMachine
    public let name: String
    public let startedAt: String
    public let hasDisplay: Bool
    public let hasStaticResolution: Bool
    public let networks: [NetworkInfo]
    private let statePath: URL
    private let logHandle: FileHandle?
    private let tmpDir: String

    /// Path to the per-VM control socket (vm.ctl in the VM directory).
    /// The host process listens here so external processes (CLI, GUI) can
    /// request graceful ACPI shutdown without killing the host.
    private let controlSocketPath: String

    /// File descriptor for the listening control socket.
    private var controlSocketFD: Int32 = -1

    /// GCD source that accepts incoming connections on the control socket.
    private var controlSource: DispatchSourceRead?

    public struct NetworkInfo {
        public let name: String
        public let mac: String
        public let helperProcess: Process
        public let clientSocketPath: String
    }

    /// The discs in the running VM, by drive number (-1: `start --iso`)
    var discs: [Int: any VZUSBDevice] = [:]

    /// What was connected to the network devices whose cable is out
    private var unplugged: [Int: VZNetworkDeviceAttachment] = [:]

    var guestAgent: GuestAgentPort?

    /// A Docker host's docker.sock relay
    public var dockerRelay: DockerRelay?

    /// A guest that powers off when this vsock port is connected to; tried
    /// before ACPI
    public var shutdownVsockPort: UInt32?

    /// The Docker host's idle shutdown check
    var idleTimer: DispatchSourceTimer?

    public private(set) var didCleanup = false
    private var stopContinuation: CheckedContinuation<Void, Never>?
    public var onStopped: ((String) -> Void)?

    init(machine: VZVirtualMachine, name: String, startedAt: String, hasDisplay: Bool,
         hasStaticResolution: Bool, networks: [NetworkInfo], statePath: URL,
         logHandle: FileHandle?, tmpDir: String) {
        self.machine = machine; self.name = name; self.startedAt = startedAt
        self.hasDisplay = hasDisplay; self.hasStaticResolution = hasStaticResolution
        self.networks = networks
        self.statePath = statePath; self.logHandle = logHandle; self.tmpDir = tmpDir
        self.controlSocketPath = statePath.deletingLastPathComponent()
            .appendingPathComponent("vm.ctl").path
        super.init()
        machine.delegate = self
    }

    private func log(_ msg: String) {
        logHandle?.write(Data("[vmctl] \(msg)\n".utf8))
    }

    func logLine(_ msg: String) { log(msg) }

    // MARK: Control Socket

    /// Creates a Unix stream socket at `<vm_dir>/vm.ctl` and begins
    /// accepting connections.  External processes connect here and send
    /// `STOP\n` or `FORCE\n` to request shutdown, or `DISC\n` to change a
    /// disc.  The listener replies with `DONE\n` once that is done.
    public func startControlListener() {
        let path = controlSocketPath
        try? FileManager.default.removeItem(atPath: path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            log("Control socket: socket() failed: \(String(cString: strerror(errno)))")
            return
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            path.withCString { cstr in
                _ = memcpy(ptr, cstr, min(path.utf8.count, 104))
            }
        }

        guard Darwin.bind(fd, withUnsafePointer(to: &addr, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { $0 }
        }), socklen_t(MemoryLayout<sockaddr_un>.size)) == 0 else {
            close(fd)
            log("Control socket: bind() failed: \(String(cString: strerror(errno)))")
            return
        }

        guard listen(fd, 2) == 0 else {
            close(fd)
            log("Control socket: listen() failed: \(String(cString: strerror(errno)))")
            return
        }

        controlSocketFD = fd

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global())
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let clientFD = accept(fd, nil, nil)
            guard clientFD >= 0 else { return }
            self.handleControlConnection(clientFD)
        }
        source.setCancelHandler {
            close(fd)
        }
        source.resume()
        controlSource = source

        log("Control socket listening at \(path)")
    }

    /// Stops the control socket listener and removes the socket file.
    private func stopControlListener() {
        controlSource?.cancel()
        controlSource = nil
        controlSocketFD = -1
        try? FileManager.default.removeItem(atPath: controlSocketPath)
    }

    /// Handles a single client connection on the control socket.
    /// Protocol:
    ///   Client sends: `STOP\n` (ACPI) or `FORCE\n` (immediate poweroff)
    ///   Server sends: `DONE\n` once the VM has stopped
    ///                 `ERROR:<message>\n` on failure
    ///   Client sends: `DISC <drive> <path>\n` to insert a disc, without a
    ///                 path to eject it
    ///   Server sends: `DONE\n` or `ERROR:<message>\n`
    private func handleControlConnection(_ clientFD: Int32) {
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = read(clientFD, &buf, buf.count)
        guard n > 0 else { close(clientFD); return }

        let line = String(decoding: buf[0..<n], as: UTF8.self)
            .trimmingCharacters(in: .newlines)
        log("Control command received: \(line)")

        if line.hasPrefix("DISC ") {
            let parts = line.dropFirst("DISC ".count).split(separator: " ", maxSplits: 1)
            Task { @MainActor [weak self] in
                do {
                    guard let self, !self.didCleanup, let drive = parts.first.flatMap({ Int($0) }) else {
                        throw VMCtlError.disc("the VM is stopping")
                    }
                    try await self.changeDisc(drive: drive, path: parts.count > 1 ? String(parts[1]) : nil)
                    Self.socketWrite(clientFD, "DONE\n")
                } catch {
                    Self.socketWrite(clientFD, "ERROR:\(error.localizedDescription)\n")
                }
                close(clientFD)
            }
            return
        }

        let force = (line.trimmingCharacters(in: .whitespaces).uppercased() == "FORCE")

        Task { @MainActor [weak self] in
            guard let self, !self.didCleanup else {
                // Already stopped — nothing to do
                Self.socketWrite(clientFD, "DONE\n")
                close(clientFD)
                return
            }
            await self.performStop(force: force)
            Self.socketWrite(clientFD, "DONE\n")
            close(clientFD)
        }
    }

    /// Write a short string to a file descriptor (used for control socket replies).
    private static func socketWrite(_ fd: Int32, _ msg: String) {
        _ = msg.withCString { cstr in
            write(fd, cstr, strlen(cstr))
        }
    }

    // MARK: Network cables

    /// - number: the network's place in the VM's settings, from 0
    @MainActor
    public func isConnected(network number: Int) -> Bool { unplugged[number] == nil }

    /// Plug a network's cable in or out. This isn't saved: after the next
    /// start all are connected.
    @MainActor
    public func setLink(ofNetwork number: Int, up: Bool) throws {
        guard machine.networkDevices.indices.contains(number) else {
            throw VMCtlError.configError("\(name) has no network \(number)")
        }
        let device = machine.networkDevices[number]
        if up, let attachment = unplugged[number] {
            device.attachment = attachment
            unplugged[number] = nil
        } else if !up, let attachment = device.attachment {
            unplugged[number] = attachment
            device.attachment = nil
        }
        log("Network \(number): \(up ? "connected" : "disconnected")")
    }

    // MARK: Stop

    /// Performs a graceful ACPI shutdown (or force stop) and waits until the
    /// VM has fully stopped.  Used by both the in-process stop path and the
    /// control socket handler.
    ///
    /// - Parameters:
    ///   - force: If `true`, immediately powers off the VM.
    ///   - acpiTimeout: Seconds to wait for the guest to honour the ACPI
    ///     shutdown request before falling back to a hard poweroff.
    @MainActor
    public func performStop(force: Bool = false, acpiTimeout: TimeInterval = 180) async {
        guard !didCleanup else { return }

        let state = machine.state
        guard state == .running || state == .starting else {
            cleanup()
            return
        }

        if force {
            log("Force stopping VM '\(name)'")
            try? await machine.stop()
            cleanup()
            return
        }

        if let port = shutdownVsockPort,
           let dev = machine.socketDevices.first as? VZVirtioSocketDevice {
            log("Requesting shutdown over vsock port \(port) for VM '\(name)'")
            if let conn = try? await dev.connect(toPort: port) { conn.close() }
        }

        // Request graceful ACPI shutdown
        log("Requesting ACPI shutdown for VM '\(name)' (timeout: \(Int(acpiTimeout))s)")
        try? machine.requestStop()

        // Poll until the guest shuts down or the timeout expires.
        // The VZVirtualMachineDelegate callbacks will set didCleanup
        // when the guest actually powers off.
        let deadline = Date().addingTimeInterval(acpiTimeout)
        while !didCleanup && Date() < deadline {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }

        if !didCleanup {
            log("ACPI shutdown timed out after \(Int(acpiTimeout))s, forcing stop")
            try? await machine.stop()
            cleanup()
        }
    }

    // MARK: Cleanup

    public func cleanup() {
        guard !didCleanup else { return }
        didCleanup = true

        // Tear down the control socket listener
        stopControlListener()
        guestAgent?.stop()
        dockerRelay?.stop()
        dockerRelay = nil
        idleTimer?.cancel()
        idleTimer = nil

        log("Cleaning up VM '\(name)'")
        for net in networks {
            net.helperProcess.end()
            try? FileManager.default.removeItem(atPath: net.clientSocketPath)
            log("Terminated vmnet-helper for \(net.name)")
        }
        try? FileManager.default.removeItem(at: statePath)
        try? FileManager.default.removeItem(atPath: tmpDir)
        log("Cleanup complete for '\(name)'")

        // Resume anyone waiting on stop *before* we remove ourselves
        let cont = stopContinuation
        stopContinuation = nil
        cont?.resume()

        // Defer removal from runningVMs and callbacks to give the
        // Virtualization framework time to finish internal cleanup.
        // This prevents deallocating the VZVirtualMachine while
        // the framework still holds references into it.
        let vmName = name
        let callback = onStopped
        let logFH = logHandle
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            // Only remove if this is still the same RunningVM instance
            if let current = VMCtl.runningVMs[vmName], current === self {
                VMCtl.runningVMs.removeValue(forKey: vmName)
            }
            callback?(vmName)
            logFH?.closeFile()
        }
    }

    /// Waits until the VM has stopped (via delegate callback) or the timeout expires.
    public func waitForStop(timeout: TimeInterval = 15) async {
        if machine.state == .stopped { return }
        await withCheckedContinuation { cont in
            stopContinuation = cont
        }
    }

    // MARK: VZVirtualMachineDelegate

    public func virtualMachine(_ vm: VZVirtualMachine, didStopWithError error: Error) {
        log("VM '\(name)' stopped with error: \(error.localizedDescription)")
        cleanup()
    }

    public func guestDidStop(_ vm: VZVirtualMachine) {
        log("VM '\(name)' guest shut down")
        cleanup()
    }
}
