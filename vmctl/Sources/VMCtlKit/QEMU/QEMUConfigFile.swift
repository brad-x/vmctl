import Foundation
import Yams

/// A QEMU VM's vm.yml, opened to change some settings. All others stay as they
/// are, also those that vmctl doesn't know.
struct QEMUConfigFile {
    private let directory: URL
    private var contents: Node
    private let permissions: Any?

    init(in directory: URL) throws {
        self.directory = directory
        guard let file = VMCtl.qemuConfigFile(in: directory) else {
            throw VMCtlError.vmNotFound(directory.lastPathComponent)
        }
        guard let contents = try Yams.compose(yaml: String(contentsOf: file, encoding: .utf8)),
              contents["VM"]?.mapping != nil else {
            throw VMCtlError.configError("\(file.path) has no VM section")
        }
        self.contents = contents
        permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions]
    }

    /// For a new VM
    init(newIn directory: URL) {
        self.directory = directory
        contents = ["VM": Node([(Node, Node)]())]
        permissions = nil
    }

    /// Change a setting; nil removes it.
    mutating func set(_ setting: QEMUConfig.CodingKeys, to value: Node?) {
        change(setting.rawValue, to: value)
    }

    /// Remove a setting that vmctl doesn't use.
    mutating func remove(_ setting: String) {
        change(setting, to: nil)
    }

    private mutating func change(_ setting: String, to value: Node?) {
        // Through the mapping, as setting nil on a Node does nothing
        guard var settings = contents["VM"]?.mapping else { return }
        settings[Node(setting)] = value
        contents["VM"] = .mapping(settings)
    }

    /// Replaces the file in one step, so that nobody reads half a file.
    func save() throws {
        let text = try Yams.serialize(node: contents, allowUnicode: true)
        let file = directory.appendingPathComponent("vm.yml")
        let new = directory.appendingPathComponent("vm.yml.new")
        // It may contain a password: never readable by more users than before
        try? FileManager.default.removeItem(at: new)
        guard FileManager.default.createFile(atPath: new.path, contents: Data(text.utf8),
                                             attributes: permissions.map { [.posixPermissions: $0] }),
              rename(new.path, file.path) == 0 else {
            throw VMCtlError.configError("cannot write \(file.path)")
        }
        // The name that the first versions used for the file
        let old = directory.appendingPathComponent(directory.lastPathComponent + ".yml")
        if old != file { try? FileManager.default.removeItem(at: old) }
    }
}

extension Node {
    /// A text setting. One that starts with a digit gets quotes: YAML would
    /// read some MAC addresses as numbers.
    static func text(_ text: String) -> Node {
        let looksLikeNumber = text.first?.isNumber ?? false
        return Node(text, Tag(.str), looksLikeNumber ? .singleQuoted : .any)
    }

    static func flag(_ flag: Bool) -> Node {
        Node(flag ? "true" : "false", Tag(.bool))
    }

    static func number(_ number: Int) -> Node {
        Node(String(number), Tag(.int))
    }

    /// Settings that belong together. Those that are nil are left out.
    static func dictionary(_ settings: [(name: String, value: Node?)]) -> Node {
        Node(settings.compactMap { name, value in value.map { (Node(name), $0) } })
    }
}
