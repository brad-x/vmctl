import Foundation

/// Connections to the sockets of a running QEMU
enum UnixSocket {
    /// nil if nobody accepts connections right now
    /// - timeout: how many seconds reads wait, 0 for as long as it takes
    static func connect(to path: String, timeout: Int = 0) throws -> FileHandle? {
        #if canImport(Glibc)
        let streamType = Int32(SOCK_STREAM.rawValue)
        #else
        let streamType = SOCK_STREAM
        #endif
        let descriptor = socket(AF_UNIX, streamType, 0)
        guard descriptor >= 0 else { throw VMCtlError.socketError("cannot make a socket") }
        let connection = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)

        if timeout > 0 {
            var limit = timeval(tv_sec: .init(timeout), tv_usec: 0)
            setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        }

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
