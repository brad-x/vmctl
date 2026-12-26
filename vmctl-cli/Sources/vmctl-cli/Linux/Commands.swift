import ArgumentParser

/// Virtualization.framework VMs, and the commands for them, are only on macOS.
let platformCommands: [ParsableCommand.Type] = [List.self, ShowQEMUCommand.self]
