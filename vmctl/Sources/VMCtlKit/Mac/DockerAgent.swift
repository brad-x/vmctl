import Foundation
import Virtualization

// MARK: - On-demand start
//
// A LaunchAgent listens on the Docker host's docker.sock. The first
// connection makes launchd run `vmctl docker serve NAME`, which boots the VM
// in its own process and relays connections to dockerd. When nothing has
// used Docker for a while (no connections, no running containers) the VM
// shuts down and the process exits; launchd keeps the socket and starts it
// again on the next docker command.
//
// vmctl keeps the agent in step with the Docker host (its name and path)
// with syncDockerAgent(), and starts a Docker host through the agent when
// there is one, so only one process ever runs the VM.

extension VMCtl {
    /// The vmctl command line tool, for the LaunchAgent. The CLI sets this
    /// to itself; the app looks for it (VMCTL_CLI overrides).
    public static var cliPath: String?

    static func findCLI() -> String? {
        if let p = ProcessInfo.processInfo.environment["VMCTL_CLI"], !p.isEmpty {
            return p
        }
        if let cliPath { return cliPath }
        // The self-contained app brings its own, of the same version
        if BundledPrograms.folder != nil, let app = Bundle.main.executableURL?.resolvingSymlinksInPath() {
            let cli = app.deletingLastPathComponent().appendingPathComponent("vmctl-cli").path
            if FileManager.default.isExecutableFile(atPath: cli) { return cli }
        }
        let candidates = ["/opt/local/bin/vmctl", "/opt/homebrew/bin/vmctl", "/usr/local/bin/vmctl"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// The agent's label. A VMCTL_HOME other than ~/.vmctl (testing) gets
    /// its own, so it never replaces the real one.
    public static var dockerAgentLabel: String {
        let base = "com.brad-x.vmctl.docker"
        guard let home = ProcessInfo.processInfo.environment["VMCTL_HOME"], !home.isEmpty else {
            return base
        }
        var h: UInt32 = 2166136261
        for b in home.utf8 { h = (h ^ UInt32(b)) &* 16777619 }
        return base + "." + String(h, radix: 16)
    }

    /// Where launchd writes the agent's output.
    public static var dockerAgentLog: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/vmctl/\(dockerAgentLabel).log")
    }

    static var dockerAgentPlist: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(dockerAgentLabel).plist")
    }

    /// The Docker host's directory and name, if there is one.
    public func dockerHost() -> (dir: URL, name: String)? {
        for dir in Self.scan().vms {
            if let cfg = try? loadConfig(dir.appendingPathComponent("vm.yaml")), cfg.vm.isDocker {
                return (dir, cfg.vm.name)
            }
        }
        return nil
    }

    private static func launchctl(_ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return -1 }
        // kickstart can hang on a job launchd has given up on
        let deadline = Date().addingTimeInterval(10)
        while p.isRunning && Date() < deadline { usleep(50_000) }
        if p.isRunning { p.terminate(); return -1 }
        return p.terminationStatus
    }

    private static var guiDomain: String { "gui/\(getuid())" }

    /// Whether the agent for this Docker host is installed and loaded.
    public func dockerAgentActive(name: String) -> Bool {
        guard let host = dockerHost(), host.name == name,
              let data = try? Data(contentsOf: Self.dockerAgentPlist),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let args = plist["ProgramArguments"] as? [String], args.last == name else { return false }
        return Self.launchctl(["print", "\(Self.guiDomain)/\(Self.dockerAgentLabel)"]) == 0
    }

    /// Installs, updates or removes the LaunchAgent to match the Docker host.
    /// Leaves it alone while the VM runs (it's the agent's process). Cheap
    /// when nothing changed: it compares the plist with the one installed.
    /// `reload` loads it again even so (launchd stops spawning a job whose
    /// program failed to run).
    @discardableResult
    public func syncDockerAgent(reload: Bool = false) -> Bool {
        let fm = FileManager.default
        let plistURL = Self.dockerAgentPlist
        let label = Self.dockerAgentLabel
        guard let host = dockerHost() else {
            if fm.fileExists(atPath: plistURL.path) {
                _ = Self.launchctl(["bootout", "\(Self.guiDomain)/\(label)"])
                try? fm.removeItem(at: plistURL)
            }
            return false
        }
        if isRunning(dir: host.dir) { return fm.fileExists(atPath: plistURL.path) }
        guard let cli = Self.findCLI() else { return false }

        let sock = Self.dockerSocket(vmDir: host.dir).path
        var env = ["PATH": "/opt/local/bin:/opt/local/sbin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"]
        if let home = ProcessInfo.processInfo.environment["VMCTL_HOME"], !home.isEmpty {
            env["VMCTL_HOME"] = home
        }
        // launchd opens these itself before vmctl runs, and macOS doesn't let
        // it into folders that need permission (another volume, Documents…),
        // where ~/.vmctl may be: so the agent's own output stays in
        // ~/Library/Logs. vmctl writes the VM's log (vm.log) itself.
        let logDir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/vmctl")
        try? fm.createDirectory(at: logDir, withIntermediateDirectories: true)
        let log = Self.dockerAgentLog.path
        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": [cli, "docker", "serve", host.name],
            "EnvironmentVariables": env,
            "Sockets": ["Docker": ["SockPathName": sock, "SockPathMode": 384]],
            "StandardOutPath": log,
            "StandardErrorPath": log,
            "ProcessType": "Interactive",
            "ThrottleInterval": 2,
        ]
        guard let data = try? PropertyListSerialization.data(
            fromPropertyList: plist, format: .xml, options: 0) else { return false }
        // The socket is gone if the host was deleted and made again
        if !reload, let current = try? Data(contentsOf: plistURL), current == data,
           fm.fileExists(atPath: sock) { return true }

        _ = Self.launchctl(["bootout", "\(Self.guiDomain)/\(label)"])
        do {
            try fm.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: plistURL, options: .atomic)
        } catch {
            return false
        }
        // The socket file of an earlier relay is in launchd's way
        try? fm.removeItem(atPath: sock)
        let ok = Self.launchctl(["bootstrap", Self.guiDomain, plistURL.path]) == 0
        if ok { Self.updateDockerContext(socket: sock) }
        return ok
    }

    /// Points a docker context named "vmctl" at the socket (made if missing;
    /// never made the current context). Only for ~/.vmctl: a test elsewhere
    /// would take docker away from the real Docker host.
    static func updateDockerContext(socket: String) {
        guard (ProcessInfo.processInfo.environment["VMCTL_HOME"] ?? "").isEmpty else { return }
        let candidates = ["/opt/local/bin/docker", "/opt/homebrew/bin/docker", "/usr/local/bin/docker"]
        guard let docker = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
        else { return }
        let host = "host=unix://\(socket)"
        for verb in ["update", "create"] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: docker)
            p.arguments = ["context", verb, "vmctl", "--description", "vmctl Docker host",
                           "--docker", host]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return }
            p.waitUntilExit()
            if p.terminationStatus == 0 { return }
        }
    }

    /// Starts the Docker host through its LaunchAgent (in the agent's
    /// process) and waits until its process runs; without an agent it runs
    /// in this process. Returns whether it went through the agent.
    /// - progress: for a new system, which may be a big download
    @MainActor @discardableResult
    public func startDocker(name: String, progress: @escaping (DockerProgress) -> Void = { _ in }) async throws -> Bool {
        syncDockerAgent()
        try await Task.detached { try self.prepareDockerSystem(name: name, progress: progress) }.value
        guard dockerAgentActive(name: name) else {
            try await start(name: name)
            return false
        }
        let dir = try resolveVMDir(name)
        if isRunning(dir: dir) { throw VMCtlError.vmAlreadyRunning(name) }
        let job = "\(Self.guiDomain)/\(Self.dockerAgentLabel)"
        if Self.launchctl(["kickstart", job]) != 0 {
            // launchd may have given up on the job: load it again
            syncDockerAgent(reload: true)
        }
        guard Self.launchctl(["kickstart", job]) == 0 else {
            throw VMCtlError.startFailed(name, "launchctl kickstart \(Self.dockerAgentLabel) failed")
        }
        // It starts the VM for a connection, even one that doesn't ask anything
        let connection = try UnixSocket.connect(to: Self.dockerSocket(vmDir: dir).path)
        defer { try? connection?.close() }
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            if isRunning(dir: dir) { return true }
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        throw VMCtlError.startFailed(name, "it didn't start; see \(vmPaths(dir).log.path)")
    }
}

// MARK: - Idle shutdown

extension RunningVM {
    /// Shuts the VM down after `minutes` with no docker connections and no
    /// running containers. Checked every minute.
    @MainActor
    public func startDockerIdleShutdown(minutes: Int) {
        guard minutes > 0, let relay = dockerRelay else { return }
        let limit = TimeInterval(minutes * 60)
        final class Box { var busySince = Date(); var checking = false }
        let box = Box()
        logLine("Docker idle shutdown after \(minutes) min")
        // A dispatch timer: `vmctl docker serve` runs dispatchMain, not a run loop
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 60, repeating: 60)
        timer.setEventHandler { [weak self] in
            guard let self, !self.didCleanup else { timer.cancel(); return }
            guard !box.checking else { return }
            box.checking = true
            Task { @MainActor in
                defer { box.checking = false }
                let activity = relay.activity
                var containers: Int? = nil
                if activity.open > 0 {
                    box.busySince = Date()
                } else {
                    containers = await self.runningContainers()
                    if (containers ?? 1) > 0 { box.busySince = Date() }
                }
                let idle = Date().timeIntervalSince(max(box.busySince, activity.last))
                guard activity.open == 0, idle >= limit else { return }
                timer.cancel()
                self.logLine("Docker idle for \(minutes) min (no connections, \(containers.map(String.init) ?? "?") containers running): shutting down")
                relay.stop()
                await self.performStop()
            }
        }
        timer.resume()
        idleTimer = timer
    }

    /// How many containers run, from dockerd over vsock (nil: no answer).
    @MainActor
    func runningContainers() async -> Int? {
        guard machine.state == .running,
              let dev = machine.socketDevices.first as? VZVirtioSocketDevice,
              let conn = try? await dev.connect(toPort: VMCtl.dockerVsockPort) else { return nil }
        let fd = conn.fileDescriptor
        let body: String? = await withCheckedContinuation { cont in
            DispatchQueue.global().async {
                var tv = timeval(tv_sec: 10, tv_usec: 0)
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                var on: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                let req = "GET /containers/json HTTP/1.1\r\nHost: docker\r\nConnection: close\r\n\r\n"
                guard req.withCString({ write(fd, $0, strlen($0)) }) > 0 else {
                    cont.resume(returning: nil); return
                }
                var out = Data()
                var buf = [UInt8](repeating: 0, count: 16384)
                while true {
                    let n = read(fd, &buf, buf.count)
                    if n <= 0 { break }
                    out.append(buf, count: n)
                }
                cont.resume(returning: String(decoding: out, as: UTF8.self))
            }
        }
        conn.close()
        guard let body, body.hasPrefix("HTTP/1.1 200"),
              let split = body.range(of: "\r\n\r\n") else { return nil }
        // Each container is an object with an "Id"
        return body[split.upperBound...].components(separatedBy: "\"Id\"").count - 1
    }
}
