import Foundation
import Virtualization

/// Lets the QEMU guest agent work in a Virtualization VM too.
///
/// The guest finds the port it knows from QEMU, so the qemu-guest-agent package
/// needs no settings. On the Mac the port is served as guest-agent.sock in the
/// VM's folder, as QEMU does it: other vmctl processes can use it as well.
final class GuestAgentPort: NSObject, VZVirtioConsoleDeviceDelegate {
    static let name = "org.qemu.guest_agent.0"
    static let socketFile = "guest-agent.sock"

    /// Our end of the port, and the virtual machine's
    private let ours: FileHandle, theirs: FileHandle
    private let queue = DispatchQueue(label: "vmctl.guest-agent")
    private var listener: DispatchSourceRead?
    private var socketPath: String?
    /// Whether the agent runs in the guest. Only used on `queue`.
    private var isOpen = false

    override init() {
        var ends: [Int32] = [-1, -1]
        socketpair(AF_UNIX, SOCK_STREAM, 0, &ends)
        ends.forEach(UnixSocket.surviveHangUp)
        ours = FileHandle(fileDescriptor: ends[0], closeOnDealloc: true)
        theirs = FileHandle(fileDescriptor: ends[1], closeOnDealloc: true)
    }

    var configuration: VZVirtioConsolePortConfiguration {
        let port = VZVirtioConsolePortConfiguration()
        port.name = Self.name
        port.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: theirs, fileHandleForWriting: theirs)
        return port
    }

    func consoleDevice(_ device: VZVirtioConsoleDevice, didOpen port: VZVirtioConsolePort) {
        if port.name == Self.name { setOpen(true) }
    }

    func consoleDevice(_ device: VZVirtioConsoleDevice, didClose port: VZVirtioConsolePort) {
        if port.name == Self.name { setOpen(false) }
    }

    func setOpen(_ open: Bool) { queue.async { self.isOpen = open } }

    func listen(in vmDirectory: URL) throws {
        let path = vmDirectory.appendingPathComponent(Self.socketFile).path
        let descriptor = try UnixSocket.listen(at: path)
        socketPath = path
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in
            let client = accept(descriptor, nil, nil)
            guard client >= 0 else { return }
            UnixSocket.surviveHangUp(client)
            // A client that is hung up on knows that there's no agent
            if let self, self.isOpen { self.relay(client) }
            close(client)
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        listener = source
    }

    func stop() {
        listener?.cancel()
        listener = nil
        if let socketPath { try? FileManager.default.removeItem(atPath: socketPath) }
    }

    /// Pass everything on, both ways, until the client leaves. The agent can
    /// only serve one at a time, so the next one waits.
    private func relay(_ client: Int32) {
        let agent = ours.fileDescriptor
        var ends = [pollfd(fd: client, events: Int16(POLLIN), revents: 0),
                    pollfd(fd: agent, events: Int16(POLLIN), revents: 0)]
        var buffer = [UInt8](repeating: 0, count: 65536)
        // Nobody keeps the agent for longer than this without a word
        while poll(&ends, 2, 10_000) > 0 {
            for (from, to) in [(0, agent), (1, client)] where ends[from].revents != 0 {
                let count = read(ends[from].fd, &buffer, buffer.count)
                guard count > 0, write(to, buffer, count) == count else { return }
            }
        }
    }
}
