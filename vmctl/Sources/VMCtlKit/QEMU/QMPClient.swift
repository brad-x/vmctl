import Foundation

/// Talks to a running QEMU over its control socket, in QEMU's JSON protocol
/// (QMP): one line for a command, one line for the reply.
///
/// QEMU serves one client at a time, so don't keep a client for long.
final class QMPClient {
    enum Failure: LocalizedError {
        /// The socket is gone or closed, as QEMU is shutting down
        case shuttingDown
        case noAnswer
        /// QEMU's own words
        case refused(String)

        var errorDescription: String? {
            switch self {
            case .shuttingDown: return "QEMU is shutting down"
            case .noAnswer: return "QEMU's control socket is busy or not answering"
            case .refused(let reason): return reason
            }
        }
    }

    private let connection: FileHandle
    /// Received, but not read as a line yet
    private var received = Data()

    init(socket path: String, timeout: Int = 15) throws {
        connection = try Self.connectWhenFree(to: path, timeout: timeout)
        _ = try readLine()                  // QEMU says hello when it's our turn
        try run("qmp_capabilities")         // it wants this before any other command
    }

    /// Run a command and return what QEMU replies, usually a dictionary.
    @discardableResult
    func run(_ command: String, _ arguments: [String: Any] = [:]) throws -> Any {
        var message: [String: Any] = ["execute": command]
        if !arguments.isEmpty { message["arguments"] = arguments }
        do {
            try connection.write(contentsOf: JSONSerialization.data(withJSONObject: message) + Data("\n".utf8))
        } catch {
            throw Failure.shuttingDown
        }

        while true {
            let reply = try JSONSerialization.jsonObject(with: readLine()) as? [String: Any] ?? [:]
            if let error = reply["error"] as? [String: Any] {
                throw Failure.refused(error["desc"] as? String ?? "QEMU refused \(command)")
            }
            if let result = reply["return"] { return result }
            // Anything else is news from QEMU, not our reply
        }
    }

    private func readLine() throws -> Data {
        while true {
            if let end = received.firstIndex(of: UInt8(ascii: "\n")) {
                let line = received[..<end]
                received = Data(received[(end + 1)...])
                return Data(line)
            }
            var buffer = [UInt8](repeating: 0, count: 4096)
            let count = read(connection.fileDescriptor, &buffer, buffer.count)
            if count == 0 { throw Failure.shuttingDown }
            if count < 0 {
                // The timeout set in connect() counts as "try again"
                throw errno == EAGAIN || errno == EWOULDBLOCK ? Failure.noAnswer : Failure.shuttingDown
            }
            received.append(contentsOf: buffer[..<count])
        }
    }

    /// While QEMU serves another client, macOS refuses new ones, and Linux lets
    /// them wait. Only when the socket is gone, QEMU is shutting down.
    private static func connectWhenFree(to path: String, timeout: Int) throws -> FileHandle {
        let deadline = Date().addingTimeInterval(TimeInterval(timeout))
        while FileManager.default.fileExists(atPath: path) {
            if let connection = try connect(to: path, timeout: timeout) { return connection }
            guard Date() < deadline else { throw Failure.noAnswer }
            Thread.sleep(forTimeInterval: 0.02)
        }
        throw Failure.shuttingDown
    }

    /// nil if nobody accepts connections right now
    private static func connect(to path: String, timeout: Int) throws -> FileHandle? {
        #if canImport(Glibc)
        let streamType = Int32(SOCK_STREAM.rawValue)
        #else
        let streamType = SOCK_STREAM
        #endif
        let descriptor = socket(AF_UNIX, streamType, 0)
        guard descriptor >= 0 else { throw Failure.noAnswer }
        let connection = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)

        var limit = timeval(tv_sec: .init(timeout), tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let room = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8.count < room else {
            throw VMCtlError.socketError("the path is too long: \(path)")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }

        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sysConnect(descriptor, $0, size)
            }
        }
        return result == 0 ? connection : nil
    }
}

/// The system's connect(), which the method above hides
private func sysConnect(_ descriptor: Int32, _ address: UnsafePointer<sockaddr>, _ size: socklen_t) -> Int32 {
    connect(descriptor, address, size)
}
