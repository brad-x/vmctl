import ArgumentParser
import VMCtlKit

// Folders for VMs, below ~/.vmctl

struct Folders: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "List the folders, as JSON")

    func run() throws {
        try printJSON(VMCtl.scan().folders)
    }
}

struct MakeFolder: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "mkdir", abstract: "Create a folder for VMs")

    @Argument(help: "Its path: Linux, or Linux/Old")
    var path: String

    func run() throws { try VMCtl.makeFolder(path) }
}

struct RemoveFolder: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "rmdir", abstract: "Remove an empty folder")

    @Argument(help: "Its path")
    var path: String

    func run() throws { try VMCtl.removeFolder(path) }
}

struct MoveFolder: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mvdir", abstract: "Move or rename a folder and its VMs, while none of them runs")

    @Argument(help: "Its path")
    var path: String

    @Argument(help: "Its new path")
    var newPath: String

    func run() throws { try VMCtl.moveFolder(path, to: newPath) }
}
