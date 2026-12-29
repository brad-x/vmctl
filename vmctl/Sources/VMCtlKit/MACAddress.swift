import Foundation

/// MAC addresses are written in several ways: "52:54:00:AB:…", "52:54:0:ab:…"
enum MACAddress {
    /// With lowercase letters and two digits in each part, to compare them
    static func normalized(_ mac: String) -> String {
        mac.lowercased().split(separator: ":").map { $0.count == 1 ? "0\($0)" : String($0) }.joined(separator: ":")
    }
}
