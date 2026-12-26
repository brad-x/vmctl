import Foundation
import ArgumentParser
import VMCtlKit

// MARK: - Entry Point

struct VMCtlCLI: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "vmctl",
        abstract: "Manages virtual machines",
        subcommands: platformCommands
    )
}

#if os(macOS)
VMCtl.cliPath = resolveExecutablePath()
#endif
VMCtlCLI.main()

// MARK: - Helpers

func pad(_ s: String, _ width: Int) -> String {
    s.count >= width ? s : s + String(repeating: " ", count: width - s.count)
}

func row(_ cols: (String, Int)...) -> String {
    cols.map { pad($0.0, $0.1) }.joined()
}

/// A word to paste into a shell: as is when it's plain, else in single quotes
/// ("Debian 13" → 'Debian 13').
func shellQuoted(_ s: String) -> String {
    let plain = CharacterSet(charactersIn:
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789@%+=:,./_-")
    if !s.isEmpty, s.unicodeScalars.allSatisfy(plain.contains) { return s }
    return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

func pidAlive(_ pid: Int) -> Bool {
    kill(pid_t(pid), 0) == 0
}
