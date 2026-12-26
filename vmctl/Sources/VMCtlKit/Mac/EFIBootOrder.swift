import Foundation

/// Virtualization.framework has no setting for the boot device: its firmware
/// tries the hard disk before any USB device, whatever order they are
/// configured in. The firmware is EDK II though, and its variable store holds
/// the usual BootOrder. This puts an entry for "the first USB disc" at the
/// head of that list, or takes it out again. The other entries, such as an
/// installed system's own, stay as they are.
enum EFIBootOrder {
    private static let entryName = "vmctl optical disc"

    /// The two kinds of variable store: the header of each variable differs.
    /// Its sizes are followed by its GUID, name and data in both.
    private struct Format {
        let signature: String
        let sizesAt: Int
        var headerSize: Int { sizesAt + 24 }
    }
    private static let formats = [
        // Apple silicon: AUTHENTICATED_VARIABLE_HEADER, with a count, a time
        // and a key before the sizes (all zero in variables like ours)
        Format(signature: "aaf32c78-947b-439a-a180-2e144ec37792", sizesAt: 36),
        // Intel: VARIABLE_HEADER
        Format(signature: "ddcf3616-3275-4164-98b6-fe85707ffe7d", sizesAt: 8),
    ]
    private static let globalVariable = guid("8be4df61-93ca-11d2-aa0d-00e098032b8c")
    /// EFI_LOAD_OPTION path: any USB mass storage device (class 8, SCSI
    /// commands, bulk-only), then the end of the path. The firmware boots the
    /// first one it finds.
    private static let usbDiscPath: [UInt8] = [
        0x03, 0x0f, 0x0b, 0x00, 0xff, 0xff, 0xff, 0xff, 0x08, 0x06, 0x50,
        0x7f, 0xff, 0x04, 0x00]

    private struct Variable {
        var header: [UInt8]     // ends with the GUID
        var name: String
        var data: [UInt8]
        var guid: [UInt8] { Array(header.suffix(16)) }
    }

    /// The store's bytes with the disc first in the boot order (or not), or
    /// nil if they already say so.
    static func updated(_ store: Data, discFirst: Bool) throws -> Data? {
        var b = [UInt8](store)
        func bad(_ why: String) -> VMCtlError {
            .configError("cannot set the boot order in the EFI variable store: \(why)")
        }
        guard b.count > 128, Array(b[40..<44]) == Array("_FVH".utf8) else { throw bad("unknown format") }
        let start = int(b, 48, 2)
        guard start + 28 < b.count, let format = formats.first(where: {
            Array(b[start..<start + 16]) == guid($0.signature)
        }) else {
            throw bad("unknown format")
        }
        let end = start + int(b, start + 16, 4)
        guard end <= b.count else { throw bad("it is truncated") }

        var live: [Variable] = []
        var p = start + 28
        while p + format.headerSize <= end, int(b, p, 2) == 0x55aa {
            let nameSize = int(b, p + format.sizesAt, 4), dataSize = int(b, p + format.sizesAt + 4, 4)
            let nameAt = p + format.headerSize
            let next = nameAt + nameSize + dataSize
            guard next <= end else { throw bad("a variable is damaged") }
            let state = b[p + 2]
            // 3f: in use; 3e: being replaced, still valid. Others are deleted.
            if state == 0x3f || state == 0x3e {
                let name = String(decoding: b[nameAt..<nameAt + nameSize].pairs, as: UTF16.self)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
                let variable = Variable(header: Array(b[p..<nameAt]), name: name,
                                        data: Array(b[nameAt + nameSize..<next]))
                // A finished replacement wins over the copy it replaces
                if let old = live.firstIndex(where: { $0.name == name && $0.guid == variable.guid }) {
                    if state == 0x3f { live[old] = variable }
                } else {
                    live.append(variable)
                }
            }
            p = (next + 3) & ~3
        }

        let title = utf16(entryName)
        let ours = live.filter {
            $0.guid == globalVariable && bootNumber($0.name) != nil
                && Array($0.data.dropFirst(6).prefix(title.count)) == title
        }
        let oldOrder = live.first { $0.name == "BootOrder" && $0.guid == globalVariable }?.data ?? []
        let ourNumbers = Set(ours.compactMap { bootNumber($0.name) })
        var order = stride(from: 0, to: oldOrder.count - 1, by: 2).map { int(oldOrder, $0, 2) }
        if discFirst {
            if ours.count == 1, let first = order.first, ourNumbers.contains(first) { return nil }
        } else if ours.isEmpty {
            return nil
        }
        order.removeAll { ourNumbers.contains($0) }
        live.removeAll { v in
            v.guid == globalVariable && (v.name == "BootOrder" || ours.contains { $0.name == v.name })
        }
        if discFirst {
            let used = Set(live.compactMap { bootNumber($0.name) }).union(order)
            guard let number = (0x0100...0xffff).first(where: { !used.contains($0) }) else {
                throw bad("no free boot entry")
            }
            // EFI_LOAD_OPTION: active, path length, title, path
            var option = bytes(1, 4)
            option += bytes(usbDiscPath.count, 2)
            option += title
            option += usbDiscPath
            live.append(global(format, String(format: "Boot%04X", number), option))
            order.insert(number, at: 0)
        }
        live.append(global(format, "BootOrder", order.flatMap { bytes($0, 2) }))

        var q = start + 28
        for i in q..<end { b[i] = 0xff }
        for v in live {
            let record = v.header + utf16(v.name) + v.data
            guard q + record.count <= end else { throw bad("it is full") }
            b.replaceSubrange(q..<q + record.count, with: record)
            q = (q + record.count + 3) & ~3
        }
        return Data(b)
    }

    static func update(_ url: URL, discFirst: Bool) throws {
        if let new = try updated(Data(contentsOf: url), discFirst: discFirst) {
            try new.write(to: url, options: .atomic)
        }
    }

    // MARK: Bytes

    /// A new non-volatile variable for boot services and the running system
    private static func global(_ format: Format, _ name: String, _ data: [UInt8]) -> Variable {
        var header = bytes(0x55aa, 2) + [0x3f, 0]
        header += bytes(7, 4)                               // attributes
        header += [UInt8](repeating: 0, count: format.sizesAt - header.count)
        header += bytes(utf16(name).count, 4)
        header += bytes(data.count, 4)
        header += globalVariable
        return Variable(header: header, name: name, data: data)
    }

    private static func bootNumber(_ name: String) -> Int? {
        guard name.count == 8, name.hasPrefix("Boot") else { return nil }
        return Int(name.dropFirst(4), radix: 16)
    }

    private static func int(_ b: [UInt8], _ at: Int, _ size: Int) -> Int {
        (0..<size).reduce(0) { $0 | Int(b[at + $1]) << (8 * $1) }
    }

    private static func bytes(_ value: Int, _ size: Int) -> [UInt8] {
        (0..<size).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    }

    private static func utf16(_ s: String) -> [UInt8] {
        (Array(s.utf16) + [0]).flatMap { bytes(Int($0), 2) }
    }

    /// GUID as EFI stores it: the first three fields little-endian
    private static func guid(_ s: String) -> [UInt8] {
        let u = withUnsafeBytes(of: UUID(uuidString: s)!.uuid) { Array($0) }
        return [u[3], u[2], u[1], u[0], u[5], u[4], u[7], u[6]] + u[8...]
    }
}

private extension ArraySlice where Element == UInt8 {
    var pairs: [UInt16] {
        stride(from: startIndex, to: endIndex - 1, by: 2).map { UInt16(self[$0]) | UInt16(self[$0 + 1]) << 8 }
    }
}
