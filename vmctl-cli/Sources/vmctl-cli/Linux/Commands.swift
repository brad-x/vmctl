import ArgumentParser
import VMCtlKit

// Linux has QEMU VMs only.

let platformCommands: [ParsableCommand.Type] = [
    Start.self, Stop.self, Reset.self, Status.self, List.self,
    Attach.self, Detach.self, BootDisc.self, Link.self, Screenshot.self, ShowQEMUCommand.self,
]
