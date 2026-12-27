import Foundation

// Running other programs and waiting for them

/// Run a program and return what it prints. If it fails, the error says what
/// it reported.
/// - input: what it reads from its standard input
@discardableResult
func runProgram(_ name: String, _ arguments: [String], input: String? = nil,
                host: QEMUHost = ThisComputer()) throws -> String {
    guard let program = name.hasPrefix("/") ? name : host.findProgram(name) else {
        throw VMCtlError.configError("\(name) not found: install it, or add it to the PATH")
    }
    let process = Process(), output = Pipe(), problems = Pipe(), inputPipe = Pipe()
    process.executableURL = URL(fileURLWithPath: program)
    process.arguments = arguments
    process.standardOutput = output
    process.standardError = problems
    process.standardInput = input == nil ? FileHandle.nullDevice : inputPipe
    try process.run()
    if let input {
        try inputPipe.fileHandleForWriting.write(contentsOf: Data(input.utf8))
        try inputPipe.fileHandleForWriting.close()
    }
    // Neither of the two is ever so long that it would block the other
    let text = output.fileHandleForReading.readDataToEndOfFile()
    let problem = problems.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        let reason = String(decoding: problem, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        throw VMCtlError.configError(reason.isEmpty ? "\(name) \(arguments.joined(separator: " ")) failed" : reason)
    }
    return String(decoding: text, as: UTF8.self)
}

/// Replace a file in one step, so that nobody reads half of it. Its owner and
/// permissions stay; a new one gets the default permissions.
func replaceFile(_ path: String, with text: String, defaultPermissions: Int = 0o644) throws {
    let files = FileManager.default
    let old = try? files.attributesOfItem(atPath: path)
    let new = path + ".new"
    try? files.removeItem(atPath: new)
    // From the start, as it may contain a password
    let permissions = old?[.posixPermissions] ?? defaultPermissions
    guard files.createFile(atPath: new, contents: Data(text.utf8),
                           attributes: [.posixPermissions: permissions]) else {
        throw VMCtlError.configError("cannot write \(path)")
    }
    if let owner = old?[.ownerAccountID] as? NSNumber, let group = old?[.groupOwnerAccountID] as? NSNumber {
        _ = chown(new, owner.uint32Value, group.uint32Value)        // only root can give files away
    }
    guard rename(new, path) == 0 else { throw VMCtlError.configError("cannot write \(path)") }
}
