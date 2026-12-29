import Foundation
import Virtualization

/// Where the clipboard of a guest can be reached: through QEMU's display, or a
/// Virtualization VM's port for SPICE's agent
@MainActor public protocol GuestClipboard: AnyObject {
    /// Share the clipboard from now on, or not.
    /// - hasText: whether the Mac's has text to offer to the guest
    func shareClipboard(_ shared: Bool, hasText: Bool)
    /// The Mac's text, after the guest asked for it
    func send(clipboardText text: String)
}

extension QEMUDisplayConnection: GuestClipboard {}

/// Connects a Virtualization VM with SPICE's agent in the guest (spice-vdagent
/// on Linux).
///
/// Virtualization can share the clipboard by itself, but only always: a guest
/// would also see what is copied while its window is in the background.
/// Changing that while the VM runs has no effect, or crashes.
@MainActor
public final class ClipboardPort: GuestClipboard {
    public var onGuestWantsText: (() -> Void)?
    public var onGuestCopied: ((String) -> Void)?

    private let port = ConsolePort(name: VZSpiceAgentPortAttachment.spiceAgentPortName)
    private let agent: SpiceAgent

    init() {
        agent = SpiceAgent { [port] in port.send($0) }
        port.onOpenChanged = { [weak self] isOpen in self?.agent.connectionChanged(isOpen: isOpen) }
        port.onReceived = { [weak self] data in
            guard let self else { return }
            for event in self.agent.receive(data) {
                switch event {
                case .wantsText: self.onGuestWantsText?()
                case .copied(let text): self.onGuestCopied?(text)
                }
            }
        }
    }

    var configuration: VZVirtioConsolePortConfiguration { port.configuration }
    func changed(_ name: String?, isOpen: Bool) { port.changed(name, isOpen: isOpen) }
    func stop() { port.stop() }

    public func shareClipboard(_ shared: Bool, hasText: Bool) { agent.share(shared, hasText: hasText) }
    public func send(clipboardText text: String) {
        if text.utf8.count <= QEMUDisplayConnection.maximumClipboard { agent.send(text: text) }
    }
}

/// Our end of a named port that a program in the guest can open
@MainActor
final class ConsolePort {
    var onOpenChanged: ((Bool) -> Void)?
    var onReceived: ((Data) -> Void)?

    private let name: String
    private let ours: FileHandle, theirs: FileHandle
    private let sending = DispatchQueue(label: "vmctl.console-port")
    private let source: DispatchSourceRead
    private var isOpen = false

    init(name: String) {
        self.name = name
        (ours, theirs) = UnixSocket.pair()
        source = DispatchSource.makeReadSource(fileDescriptor: ours.fileDescriptor, queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.receive() } }
        source.resume()
    }

    var configuration: VZVirtioConsolePortConfiguration {
        let port = VZVirtioConsolePortConfiguration()
        port.name = name
        port.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: theirs, fileHandleForWriting: theirs)
        return port
    }

    func changed(_ name: String?, isOpen: Bool) {
        guard name == self.name, isOpen != self.isOpen else { return }
        self.isOpen = isOpen
        onOpenChanged?(isOpen)
    }

    /// Dropped if nobody is there: it would wait for whoever opens the port next.
    func send(_ data: Data) {
        guard isOpen else { return }
        sending.async { [ours] in try? ours.write(contentsOf: data) }
    }

    private func receive() {
        var buffer = [UInt8](repeating: 0, count: 65536)
        let count = read(ours.fileDescriptor, &buffer, buffer.count)
        if count > 0 { onReceived?(Data(buffer[..<count])) } else { stop() }
    }

    func stop() { source.cancel() }
}

/// Tells the ports of a VM when a program in the guest opens or closes them
final class ConsolePortObserver: NSObject, VZVirtioConsoleDeviceDelegate {
    private let changed: (_ name: String?, _ isOpen: Bool) -> Void

    init(_ changed: @escaping (_ name: String?, _ isOpen: Bool) -> Void) { self.changed = changed }

    func consoleDevice(_ device: VZVirtioConsoleDevice, didOpen port: VZVirtioConsolePort) { changed(port.name, true) }
    func consoleDevice(_ device: VZVirtioConsoleDevice, didClose port: VZVirtioConsolePort) { changed(port.name, false) }
}

extension VMCtl {
    public func sharesClipboard(name: String) -> Bool {
        guard let file = try? resolveVMDir(name).appendingPathComponent("vm.yaml"),
              let cfg = try? loadConfig(file) else { return false }
        return cfg.vm.clipboard ?? true
    }

    public func setClipboard(name: String, _ isOn: Bool) throws {
        let file = try resolveVMDir(name).appendingPathComponent("vm.yaml")
        var cfg = try loadConfig(file)
        cfg.vm.clipboard = isOn
        try saveConfig(cfg, to: file)
    }
}
