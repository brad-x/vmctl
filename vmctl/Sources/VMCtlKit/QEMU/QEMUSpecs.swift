import Foundation

// Settings as they are typed on the command line: "name=data,size=64G"

/// A list of key=value pairs, such as "name=data,size=64G"
private struct KeyValueSpec {
    private var values: [String: String] = [:]
    private let text: String

    /// - keys: the ones that are allowed
    init(_ text: String, keys: Set<String>) throws {
        self.text = text
        for pair in text.split(separator: ",") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = parts[0].lowercased()
            guard parts.count == 2, keys.contains(key) else {
                throw VMCtlError.configError("\"\(pair)\" in \"\(text)\": expected "
                    + keys.sorted().map { $0 + "=…" }.joined(separator: ", "))
            }
            values[key] = String(parts[1])
        }
    }

    func text(_ key: String) -> String? { values[key] }

    func required(_ key: String) throws -> String {
        guard let value = values[key], !value.isEmpty else {
            throw VMCtlError.configError("\"\(text)\" needs \(key)=…")
        }
        return value
    }

    func flag(_ key: String) -> Bool? {
        values[key].map { ["1", "true", "yes", "on"].contains($0.lowercased()) }
    }

    func number(_ key: String) throws -> Int? {
        guard let value = values[key] else { return nil }
        guard let number = Int(value) else {
            throw VMCtlError.configError("\(key) is a number, not \(value)")
        }
        return number
    }
}

extension QEMUDisk {
    /// name=NAME[,size=SIZE], or shorter NAME[:SIZE]
    public init(spec: String) throws {
        if spec.contains("=") {
            let values = try KeyValueSpec(spec, keys: ["name", "size"])
            self.init(name: try values.required("name"), size: values.text("size"))
        } else {
            let parts = spec.split(separator: ":", maxSplits: 1).map(String.init)
            self.init(name: parts.first ?? "", size: parts.count == 2 ? parts[1] : nil)
        }
    }
}

extension QEMUNetwork {
    /// mode=shared,subnet=10.40.0.0/16 or mode=bridged,bridge=en0, and
    /// optionally mac=…
    /// - existing: the VM's networks up to now. The same network keeps its MAC
    ///   address, so that the guest doesn't take it for a new one.
    public static func list(from specs: [String], existing: [QEMUNetwork] = []) throws -> [QEMUNetwork] {
        if specs == ["none"] { return [] }
        var known = existing
        return try specs.map { spec in
            let values = try KeyValueSpec(spec, keys: ["mode", "subnet", "bridge", "mac"])
            var network = QEMUNetwork(mode: try values.required("mode"), subnet: values.text("subnet"),
                                      bridge: values.text("bridge"), mac: values.text("mac") ?? "")
            if network.mac.isEmpty {
                let same = known.firstIndex {
                    $0.mode == network.mode && $0.subnet == network.subnet && $0.bridge == network.bridge
                }
                network.mac = same.map { known.remove(at: $0).mac } ?? randomMAC()
            }
            return network
        }
    }
}

extension QEMUShare {
    /// tag=home,path=/Users/me and more: see the help of `vmctl create`
    public static func list(from specs: [String]) throws -> [QEMUShare] {
        if specs == ["none"] { return [] }
        return try specs.map(QEMUShare.init(spec:))
    }

    private init(spec: String) throws {
        let values = try KeyValueSpec(spec, keys: [
            "type", "tag", "path", "readonly", "security_model", "virtiofsd", "guest_uid", "guest_gid",
            "host_uid", "host_gid", "xattr", "xattrmap",
        ])
        let folder = NSString(string: try values.required("path")).expandingTildeInPath
        tag = try values.required("tag")
        path = URL(fileURLWithPath: folder).standardizedFileURL.path
        type = values.text("type") ?? "9p"
        readOnly = values.flag("readonly") ?? false
        securityModel = values.text("security_model") ?? (type == "9p" ? "mapped-xattr" : nil)
        virtiofsd = values.text("virtiofsd")
        guestUserID = try values.number("guest_uid")
        guestGroupID = try values.number("guest_gid")
        hostUserID = try values.number("host_uid")
        hostGroupID = try values.number("host_gid")
        extendedAttributes = values.flag("xattr")
        extendedAttributeMap = values.text("xattrmap")
    }
}
