import Foundation

/// A QEMU on this computer, and how it can show a VM. vmctl's own QEMU, and the
/// ports made from it, hand the screen to a window of vmctl's. Any other one
/// is "external": it shows a VM in its own way, which vmctl has no say in.
public struct QEMUProgram: Equatable {
    public let path: String
    /// "10.0.12"; nil if it doesn't say
    public let version: String?
    /// QEMU's names for the kinds of display it was built with
    public let displays: Set<String>
    /// Its kinds of character devices, which connect guests with other programs
    public var chardevs: Set<String> = []
    /// Whether the window of an external one has a Retina mode
    public var hasRetina = false

    /// Whether it's one that vmctl's own window can't show
    public var isExternal: Bool { !displays.contains(QEMUCommandBuilder.ownWindow) }
    /// Whether an external one can open a window on a Mac
    public var hasCocoa: Bool { displays.contains("cocoa") }
    /// Whether a VM can have a window on a Mac, of either kind
    public var hasWindow: Bool { !isExternal || hasCocoa }

    // MARK: Asking the program

    /// It's asked once, and again when another version is installed.
    public static func inspect(_ path: String) -> QEMUProgram {
        let file = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let changed = (try? FileManager.default.attributesOfItem(atPath: file))?[.modificationDate] as? Date
        if let known = answers.withLock({ $0[path] }), known.changed == changed { return known.program }

        let version = try? runProgram(path, ["--version"])
        let displays = try? runProgram(path, ["-display", "help"])
        var program = QEMUProgram(path: path, version: version.flatMap(Self.version(in:)),
                                  displays: displays.map(Self.displays(inHelp:)) ?? [])
        if !program.isExternal, let help = try? runProgram(path, ["-machine", "none", "-chardev", "help"]) {
            program.chardevs = Self.displays(inHelp: help)
        }
        if program.isExternal, program.hasCocoa {
            program.hasRetina = ThisComputer().qemuAcceptsDisplay("cocoa,retina=off", program: path)
        }
        answers.withLock { $0[path] = Answer(program: program, changed: changed) }
        return program
    }

    private struct Answer {
        let program: QEMUProgram
        let changed: Date?
    }

    private static let answers = Locked<[String: Answer]>([:])

    /// From "QEMU emulator version 10.0.12 (…)"
    static func version(in text: String) -> String? {
        let start = "QEMU emulator version "
        guard text.hasPrefix(start) else { return nil }
        return text.dropFirst(start.count).split(whereSeparator: \.isWhitespace).first.map(String.init)
    }

    /// The list has one name on each line, between a title and an empty line.
    static func displays(inHelp help: String) -> Set<String> {
        let lines = help.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let title = lines.firstIndex(where: { $0.hasSuffix("types:") }) else { return [] }
        return Set(lines[(title + 1)...].prefix { !$0.isEmpty })
    }
}

/// A value that several threads use
private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func withLock<Result>(_ action: (inout Value) -> Result) -> Result {
        lock.lock()
        defer { lock.unlock() }
        return action(&value)
    }
}

extension QEMUConfig {
    /// The QEMU program that runs this VM: its own choice, or the one for its
    /// kind of computer. nil if there is none.
    func programPath(on host: QEMUHost) -> String? {
        if let customBinary, !customBinary.isEmpty { return customBinary }
        return host.findProgram("qemu-system-\(architectureName ?? QEMUArchitecture.x86.rawValue)")
    }
}

extension QEMUVM {
    /// The QEMU that will run it at the next start; nil if there is none
    public var program: QEMUProgram? {
        config.programPath(on: ThisComputer()).map(QEMUProgram.inspect)
    }
}
