import Foundation

// MARK: - Errors

public enum VMCtlError: LocalizedError {
    case vmNotFound(String)
    case vmAlreadyExists(String)
    case vmAlreadyRunning(String)
    case vmNotRunning(String)
    case startFailed(String, String)
    case invalidNetworkSpec(String)
    case invalidSize(String)
    case configError(String)
    case socketError(String)
    case socketTimeout(String)
    case disc(String)
    case qemuFailed(String, String)

    public var errorDescription: String? {
        switch self {
        case .vmNotFound(let n): return "VM '\(n)' not found in \(VMCtl.vmctlHome.path)"
        case .vmAlreadyExists(let n): return "VM '\(n)' already exists"
        case .vmAlreadyRunning(let n): return "VM '\(n)' is already running"
        case .vmNotRunning(let n): return "VM '\(n)' is not running"
        case .startFailed(let n, let d): return "VM '\(n)' failed to start: \(d)"
        case .invalidNetworkSpec(let s): return "Invalid network spec: \(s)"
        case .invalidSize(let s): return "Invalid size: \(s)"
        case .configError(let s): return "Config error: \(s)"
        case .socketError(let s): return "Socket error: \(s)"
        case .socketTimeout(let p): return "Timeout waiting for socket \(p)"
        case .disc(let s): return s
        case .qemuFailed(let n, let d): return "VM '\(n)': \(d)"
        }
    }
}

// MARK: - Network Spec Parsing

public struct NetworkSpec {
    public static func parse(_ spec: String) throws -> NetworkConfig {
        var parts: [String: String] = [:]
        for item in spec.split(separator: ",") {
            guard let eq = item.firstIndex(of: "=") else {
                throw VMCtlError.invalidNetworkSpec("Expected key=value in '\(item)'")
            }
            let k = String(item[item.startIndex..<eq]).trimmingCharacters(in: .whitespaces)
            let v = String(item[item.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            parts[k] = v
        }
        guard let name = parts["name"] else { throw VMCtlError.invalidNetworkSpec("Missing 'name'") }
        guard let mode = parts["mode"] else { throw VMCtlError.invalidNetworkSpec("Missing 'mode'") }

        switch mode {
        case "shared":
            guard let s = parts["start"], let e = parts["end"], let m = parts["mask"] else {
                throw VMCtlError.invalidNetworkSpec("Shared requires start, end, mask")
            }
            return NetworkConfig(name: name, mode: mode, start_address: s, end_address: e, subnet_mask: m)
        case "bridged":
            guard let iface = parts["interface"] else {
                throw VMCtlError.invalidNetworkSpec("Bridged requires 'interface'")
            }
            return NetworkConfig(name: name, mode: mode, interface: iface)
        default:
            throw VMCtlError.invalidNetworkSpec("Unknown mode: \(mode)")
        }
    }

    public static var defaultShared: NetworkConfig {
        NetworkConfig(name: "eth0", mode: "shared", start_address: "10.0.4.10",
                      end_address: "10.0.4.200", subnet_mask: "255.255.255.0")
    }
}
