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

    private let connection: LineConnection

    init(socket path: String, timeout: Int = 15) throws {
        connection = LineConnection(try Self.connectWhenFree(to: path, timeout: timeout))
        _ = try connection.receive()        // QEMU says hello when it's our turn
        try run("qmp_capabilities")         // it wants this before any other command
    }

    /// Run a command and return what QEMU replies, usually a dictionary.
    @discardableResult
    func run(_ command: String, _ arguments: [String: Any] = [:]) throws -> Any {
        var message: [String: Any] = ["execute": command]
        if !arguments.isEmpty { message["arguments"] = arguments }
        try connection.send(message)

        while true {
            let reply = try connection.receive()
            if let error = reply["error"] as? [String: Any] {
                throw Failure.refused(error["desc"] as? String ?? "QEMU refused \(command)")
            }
            if let result = reply["return"] { return result }
            // Anything else is news from QEMU, not our reply
        }
    }

    /// While QEMU serves another client, macOS refuses new ones, and Linux lets
    /// them wait. Only when the socket is gone, QEMU is shutting down.
    private static func connectWhenFree(to path: String, timeout: Int) throws -> FileHandle {
        let deadline = Date().addingTimeInterval(TimeInterval(timeout))
        while FileManager.default.fileExists(atPath: path) {
            if let connection = try UnixSocket.connect(to: path, timeout: timeout) { return connection }
            guard Date() < deadline else { throw Failure.noAnswer }
            Thread.sleep(forTimeInterval: 0.02)
        }
        throw Failure.shuttingDown
    }
}

/// Sends and receives JSON, one line for each message
final class LineConnection {
    private let handle: FileHandle, output: FileHandle
    /// Received, but not read as a line yet
    private var received = Data()

    /// - writingTo: if that is another file
    init(_ handle: FileHandle, writingTo output: FileHandle? = nil) {
        self.handle = handle
        self.output = output ?? handle
    }

    func send(_ message: [String: Any]) throws {
        do {
            try output.write(contentsOf: JSONSerialization.data(withJSONObject: message) + Data("\n".utf8))
        } catch {
            throw QMPClient.Failure.shuttingDown
        }
    }

    func receive() throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: readLine()) as? [String: Any] ?? [:]
    }

    private func readLine() throws -> Data {
        while true {
            if let end = received.firstIndex(of: UInt8(ascii: "\n")) {
                let line = received[..<end]
                received = Data(received[(end + 1)...])
                return Data(line)
            }
            var buffer = [UInt8](repeating: 0, count: 4096)
            let count = read(handle.fileDescriptor, &buffer, buffer.count)
            if count == 0 { throw QMPClient.Failure.shuttingDown }
            if count < 0 {
                // The timeout set in connect() counts as "try again"
                throw errno == EAGAIN || errno == EWOULDBLOCK ? QMPClient.Failure.noAnswer : QMPClient.Failure.shuttingDown
            }
            received.append(contentsOf: buffer[..<count])
        }
    }
}
