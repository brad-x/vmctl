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
        #if os(macOS)
        surviveHangUp(descriptor)
        #endif

        if timeout > 0 {
            var limit = timeval(tv_sec: .init(timeout), tv_usec: 0)
            setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        }

        var address = try address(of: path)
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sysConnect(descriptor, $0, size)
            }
        }
        return result == 0 ? connection : nil
    }

    private static func address(of path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let room = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8.count < room else {
            throw VMCtlError.socketError("the path is too long: \(path)")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        return address
    }

    #if os(macOS)
    /// Writing to somebody who has left would end this program otherwise.
    static func surviveHangUp(_ descriptor: Int32) {
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Two connected sockets
    /// - inPieces: what is written at once is also read at once
    static func pair(inPieces: Bool = false) -> (FileHandle, FileHandle) {
        var ends: [Int32] = [-1, -1]
        socketpair(AF_UNIX, inPieces ? SOCK_DGRAM : SOCK_STREAM, 0, &ends)
        ends.forEach(surviveHangUp)
        return (FileHandle(fileDescriptor: ends[0], closeOnDealloc: true),
                FileHandle(fileDescriptor: ends[1], closeOnDealloc: true))
    }

    /// Make a socket that others connect to, instead of one left behind there.
    static func listen(at path: String) throws -> Int32 {
        var address = try address(of: path)
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw VMCtlError.socketError("cannot make a socket") }
        try? FileManager.default.removeItem(atPath: path)
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, size) }
        }
        guard bound == 0, Darwin.listen(descriptor, 4) == 0 else {
            close(descriptor)
            throw VMCtlError.socketError("cannot listen at \(path)")
        }
        return descriptor
    }
    #endif
}

/// The system's connect(), which the method above hides
private func sysConnect(_ descriptor: Int32, _ address: UnsafePointer<sockaddr>, _ size: socklen_t) -> Int32 {
    connect(descriptor, address, size)
}
