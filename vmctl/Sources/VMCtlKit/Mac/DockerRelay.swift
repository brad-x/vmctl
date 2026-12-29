import Foundation
import Virtualization

// MARK: - Docker socket relay

/// Listens on a Docker host's docker.sock on the Mac and relays each
/// connection to dockerd in the guest over vsock. Connections made while the
/// guest is still booting wait for dockerd (up to `connectTimeout`).
public final class DockerRelay {
    public let socketPath: String
    private let machine: VZVirtualMachine
    private let port: UInt32
    private let connectTimeout: TimeInterval
    private let log: (String) -> Void
    private var source: DispatchSourceRead?
    /// A listening socket launchd made and owns the path of
    private let inheritedFD: Int32?
    private let lock = NSLock()
    private var active = 0
    private var lastActivity = Date()

    init(socketPath: String, machine: VZVirtualMachine, port: UInt32,
         listenFD: Int32? = nil,
         connectTimeout: TimeInterval = 180, log: @escaping (String) -> Void) {
        self.socketPath = socketPath; self.machine = machine; self.port = port
        self.inheritedFD = listenFD
        self.connectTimeout = connectTimeout; self.log = log
    }

    /// Connections open now, and when the last one closed (or opened).
    public var activity: (open: Int, last: Date) {
        lock.lock(); defer { lock.unlock() }
        return (active, lastActivity)
    }

    private func opened() { lock.lock(); active += 1; lastActivity = Date(); lock.unlock() }
    private func closed() { lock.lock(); active -= 1; lastActivity = Date(); lock.unlock() }

    public func start() throws {
        // A client that hangs up mid-write must not kill the VM's process
        signal(SIGPIPE, SIG_IGN)
        let fd: Int32
        if let inheritedFD {
            fd = inheritedFD
        } else {
            fd = try bindSocket()
        }
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global())
        src.setEventHandler { [weak self] in
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            guard let self else { close(client); return }
            self.opened()
            self.connectGuest(client: client, deadline: Date().addingTimeInterval(self.connectTimeout))
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        source = src
        log("Docker socket at \(socketPath)\(inheritedFD != nil ? " (from launchd)" : "")")
    }

    private func bindSocket() throws -> Int32 {
        try? FileManager.default.removeItem(atPath: socketPath)
        guard socketPath.utf8.count < 104 else {
            throw VMCtlError.socketError("\(socketPath) is too long for a Unix socket")
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw VMCtlError.socketError("socket(): \(String(cString: strerror(errno)))") }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            socketPath.withCString { _ = memcpy(ptr, $0, socketPath.utf8.count) }
        }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(fd, 64) == 0 else {
            let err = String(cString: strerror(errno))
            close(fd)
            throw VMCtlError.socketError("\(socketPath): \(err)")
        }
        chmod(socketPath, 0o600)
        return fd
    }

    /// Stops accepting connections. Under launchd the socket stays: new
    /// connections wait there and start the VM again.
    public func stop() {
        source?.cancel()
        source = nil
        if inheritedFD == nil {
            try? FileManager.default.removeItem(atPath: socketPath)
        }
    }

    /// Connects to the guest's vsock port, retrying until dockerd listens.
    private func connectGuest(client: Int32, deadline: Date) {
        DispatchQueue.main.async { [self] in
            if machine.state == .starting, Date() < deadline {
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
                    self.connectGuest(client: client, deadline: deadline)
                }
                return
            }
            guard machine.state == .running,
                  let dev = machine.socketDevices.first as? VZVirtioSocketDevice else {
                close(client)
                closed()
                return
            }
            dev.connect(toPort: port) { [self] result in
                switch result {
                case .success(let conn):
                    pump(client: client, guest: conn)
                case .failure:
                    if Date() < deadline {
                        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
                            self.connectGuest(client: client, deadline: deadline)
                        }
                    } else {
                        log("Docker socket: dockerd didn't answer on vsock port \(port)")
                        close(client)
                        closed()
                    }
                }
            }
        }
    }

    /// Copies bytes both ways until both sides have closed. The connection
    /// object owns the vsock descriptor, so it's kept until then.
    private func pump(client: Int32, guest: VZVirtioSocketConnection) {
        let g = guest.fileDescriptor
        var on: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(g, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let group = DispatchGroup()
        for (from, to) in [(client, g), (g, client)] {
            group.enter()
            Thread.detachNewThread {
                var buf = [UInt8](repeating: 0, count: 64 * 1024)
                copy: while true {
                    let n = read(from, &buf, buf.count)
                    if n <= 0 { break }
                    var off = 0
                    while off < n {
                        let w = buf.withUnsafeBytes { write(to, $0.baseAddress! + off, n - off) }
                        if w <= 0 { break copy }
                        off += w
                    }
                }
                shutdown(to, SHUT_WR)
                group.leave()
            }
        }
        group.notify(queue: .global()) { [self] in
            close(client)
            guest.close()
            closed()
        }
    }
}
