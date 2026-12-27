import Foundation

extension QEMUVM {
    /// Start the VM in a vmctl process of its own, which stays with it until
    /// it ends, and return QEMU's process ID when it's ready.
    /// - window: show it in a window, rather than over VNC
    /// - vmctl: the command line program
    public func startInBackground(window: Bool, vmctl: URL) throws -> Int {
        guard state == .stopped else { throw VMCtlError.vmAlreadyRunning(name) }
        let log = directory.appendingPathComponent("start.log")
        try Data().write(to: log)       // only what this start says

        let process = Process()
        process.executableURL = vmctl
        process.arguments = ["start", name, "--foreground"] + (window ? ["--gui"] : [])
        process.standardInput = FileHandle.nullDevice
        let output = try FileHandle(forWritingTo: log)
        process.standardOutput = output
        process.standardError = output
        try process.run()

        while process.isRunning {
            if answers, case .running(let pid) = state { return pid }
            Thread.sleep(forTimeInterval: 0.1)
        }
        let messages = ((try? String(contentsOf: log, encoding: .utf8)) ?? "")
            .split(separator: "\n").filter { !$0.hasPrefix("Command: ") }.suffix(5)
        throw VMCtlError.startFailed(name, "\n" + messages.joined(separator: "\n") + "\nLog: \(log.path)")
    }
}
