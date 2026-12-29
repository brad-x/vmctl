import Foundation
import Virtualization

/// Lets the QEMU guest agent work in a Virtualization VM too.
///
/// The guest finds the port it knows from QEMU, so the qemu-guest-agent package
/// needs no settings. On the Mac the port is served as guest-agent.sock in the
/// VM's folder, as QEMU does it: other vmctl processes can use it as well.
final class GuestAgentPort {
    static let name = "org.qemu.guest_agent.0"
    static let socketFile = "guest-agent.sock"

    // Pipes, where Virtualization can always write: see ConsolePort
    private let toGuest = Pipe(), fromGuest = Pipe()
    private let queue = DispatchQueue(label: "vmctl.guest-agent")
    private var listener: DispatchSourceRead?
    private var socketPath: String?
    /// Whether the agent runs in the guest. Only used on `queue`.
    private var isOpen = false

    var configuration: VZVirtioConsolePortConfiguration {
        let port = VZVirtioConsolePortConfiguration()
        port.name = Self.name
        port.attachment = VZFileHandleSerialPortAttachment(
            fileHandleForReading: toGuest.fileHandleForReading, fileHandleForWriting: fromGuest.fileHandleForWriting)
        return port
    }

    func changed(_ name: String?, isOpen: Bool) {
        if name == Self.name { queue.async { self.isOpen = isOpen } }
    }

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
        let answers = fromGuest.fileHandleForReading.fileDescriptor
        var ends = [pollfd(fd: client, events: Int16(POLLIN), revents: 0),
                    pollfd(fd: answers, events: Int16(POLLIN), revents: 0)]
        var buffer = [UInt8](repeating: 0, count: 65536)
        // Nobody keeps the agent for longer than this without a word
        while poll(&ends, 2, 10_000) > 0 {
            for (from, to) in [(0, toGuest.fileHandleForWriting.fileDescriptor), (1, client)] where ends[from].revents != 0 {
                let count = read(ends[from].fd, &buffer, buffer.count)
                guard count > 0, write(to, buffer, count) == count else { return }
            }
        }
    }
}
