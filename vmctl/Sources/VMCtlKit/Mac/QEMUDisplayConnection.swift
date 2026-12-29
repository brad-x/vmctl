import CoreGraphics
import Foundation
import IOSurface

/// The mouse pointer that the guest wants to see
public struct QEMUPointer: Equatable {
    public let width: Int, height: Int
    /// The point in it that clicks
    public let hotX: Int, hotY: Int
    /// BGRA, not premultiplied
    public let pixels: Data
}

/// What a display connection tells its window, on the main thread
@MainActor public protocol QEMUDisplayConnectionDelegate: AnyObject {
    /// Show this picture, and call `shown` once it's on the screen: only then
    /// QEMU draws into the one before it.
    func display(shows surface: IOSurface, shown: @escaping @Sendable () -> Void)
    func display(pointer: QEMUPointer)
    func display(pointerAt point: CGPoint, visible: Bool)
    /// Whether the guest takes positions (a tablet) or movements (a mouse)
    func display(takesPositions: Bool)
    /// The guest wants the Mac's text: answer with send(clipboardText:)
    func displayWantsClipboard()
    /// Text was copied in the guest
    func display(copied text: String)
    /// The VM ended, or another window took over
    func displayDisconnected()
}

/// Talks to the display of a running QEMU, started with `-display vmctl`.
/// Closing the connection doesn't touch the VM; another one can be made later.
///
/// QEMU's side, and how it works, are in include/ui/vmctl-display.h of brad/qemu: change
/// both together.
public final class QEMUDisplayConnection: @unchecked Sendable {
    private static let version: UInt32 = 1

    private enum Outgoing: UInt32 {
        case hello = 1, frameDone, key, button, moveTo, moveBy, window, releaseKeys, clipboard, clipboardText
    }

    private enum Incoming: UInt32 {
        case welcome = 101, surfaces, frame, pointer, pointerAt, mouseMode, clipboardRequest, guestClipboard
    }

    /// In QEMU's order
    public enum Button: UInt32 {
        case left, middle, right, wheelUp, wheelDown, side, extra, wheelLeft, wheelRight
    }

    private weak var delegate: QEMUDisplayConnectionDelegate?
    private let socket: FileHandle
    /// QEMU sends the surfaces here
    private let port: mach_port_t
    private let sending = DispatchQueue(label: "vmctl.qemu-display.send")

    // Only used on the reading thread
    private var surfaces: [IOSurface] = []
    private var surfaceSet: UInt32 = 0
    /// On the screen, to give back when the next one is
    private let current = Current()

    private final class Current: @unchecked Sendable {
        private let lock = NSLock()
        private var frame: (set: UInt32, index: UInt32)?
        func replace(with new: (set: UInt32, index: UInt32)) -> (set: UInt32, index: UInt32)? {
            lock.lock()
            defer { lock.unlock() }
            defer { frame = new }
            return frame
        }
    }

    public init(to path: String, delegate: QEMUDisplayConnectionDelegate) throws {
        guard let socket = try UnixSocket.connect(to: path) else {
            throw VMCtlError.socketError("QEMU's display doesn't answer at \(path)")
        }
        var on: Int32 = 1
        setsockopt(socket.fileDescriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        self.socket = socket
        self.delegate = delegate

        // Nobody else can guess the name
        let service = "vmctl.display.\(UUID().uuidString)"
        var port = mach_port_t(MACH_PORT_NULL)
        let result = bootstrapCheckIn(bootstrap_port, service, &port)
        guard result == KERN_SUCCESS else {
            throw VMCtlError.socketError("cannot receive the VM's screen: error \(result)")
        }
        self.port = port
        var limits = mach_port_limits(mpl_qlimit: 32)
        withUnsafeMutablePointer(to: &limits) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: 1) {
                _ = mach_port_set_attributes(mach_task_self_, port, MACH_PORT_LIMITS_INFO, $0, 1)
            }
        }

        send(.hello, [Self.version], extra: Data(service.utf8))
        let thread = Thread { [weak self] in self?.receive() }
        thread.name = "QEMU display"
        thread.qualityOfService = .userInteractive
        // Keeps the connection for as long as QEMU has it: see receive()
        thread.start()
    }

    deinit {
        mach_port_mod_refs(mach_task_self_, port, MACH_PORT_RIGHT_RECEIVE, -1)
    }

    /// Stop showing the VM, which runs on.
    public func close() { shutdown(socket.fileDescriptor, SHUT_RDWR) }

    // MARK: To the guest

    /// - key: a Linux key code (KEY_...)
    public func key(_ key: UInt32, down: Bool) { send(.key, [key, down ? 1 : 0]) }
    public func button(_ button: Button, down: Bool) { send(.button, [button.rawValue, down ? 1 : 0]) }
    public func releaseKeys() { send(.releaseKeys, []) }

    /// Move the pointer to a point of a screen of this size.
    public func move(to point: CGPoint, in size: CGSize) {
        guard size.width >= 1, size.height >= 1 else { return }
        send(.moveTo, [UInt32(min(max(point.x, 0), size.width)), UInt32(min(max(point.y, 0), size.height)),
                       UInt32(size.width), UInt32(size.height)])
    }

    public func move(byX x: Int, y: Int) {
        send(.moveBy, [UInt32(bitPattern: Int32(clamping: x)), UInt32(bitPattern: Int32(clamping: y))])
    }

    /// Tell the guest the window's size, which most then use for their screen.
    public func windowChanged(pixels: CGSize, millimetres: CGSize, refreshRate: Double) {
        send(.window, [pixels.width, pixels.height, millimetres.width, millimetres.height, refreshRate * 1000]
            .map { UInt32(max($0.rounded(), 0)) })
    }

    // MARK: Clipboard

    /// The most text QEMU takes, in bytes
    static let maximumClipboard = 1_000_000

    /// Share the clipboard from now on, or not. An older QEMU ignores this.
    /// - hasText: whether the Mac's has text to offer to the guest
    public func shareClipboard(_ shared: Bool, hasText: Bool) {
        send(.clipboard, [shared ? 1 : 0, hasText ? 1 : 0])
    }

    /// Only after displayWantsClipboard()
    public func send(clipboardText text: String) {
        let data = Data(text.utf8)
        if !data.isEmpty, data.count <= Self.maximumClipboard { send(.clipboardText, [], extra: data) }
    }

    /// What a guest copied, as a Mac has it: Windows ends lines with two characters.
    static func text(fromGuest data: Data) -> String {
        var data = data
        while data.last == 0 { data.removeLast() }
        return String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
    }

    // MARK: Messages

    private func send(_ type: Outgoing, _ values: [UInt32], extra: Data = Data()) {
        var message = Data()
        for value in [type.rawValue, UInt32(values.count * 4 + extra.count)] + values {
            withUnsafeBytes(of: value) { message.append(contentsOf: $0) }
        }
        message.append(extra)
        // When this fails, receive() notices as well
        sending.async { [socket] in try? socket.write(contentsOf: message) }
    }

    private func receive() {
        while let header = read(8) {
            let numbers = Self.numbers(in: header)
            guard numbers[1] <= 64 << 20, let body = read(Int(numbers[1])),
                  handle(Incoming(rawValue: numbers[0]), body) else { break }
        }
        close()
        DispatchQueue.main.async { [weak delegate] in delegate?.displayDisconnected() }
    }

    private func read(_ count: Int) -> Data? {
        guard count > 0 else { return Data() }
        var data = Data(count: count)
        var done = 0
        while done < count {
            let result = data.withUnsafeMutableBytes {
                Darwin.read(socket.fileDescriptor, $0.baseAddress! + done, count - done)
            }
            if result < 0, errno == EINTR { continue }
            guard result > 0 else { return nil }
            done += result
        }
        return data
    }

    private static func numbers(in data: Data, count: Int? = nil) -> [UInt32] {
        data.withUnsafeBytes { bytes in
            (0 ..< (count ?? bytes.count / 4)).map { bytes.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self) }
        }
    }

    /// Returns false if QEMU makes no sense.
    private func handle(_ type: Incoming?, _ body: Data) -> Bool {
        let least: [Incoming: Int] = [.welcome: 1, .surfaces: 4, .frame: 2, .pointer: 4, .pointerAt: 3, .mouseMode: 1,
                                      .clipboardRequest: 0, .guestClipboard: 0]
        guard let type else { return true }         // from a newer QEMU
        guard let count = least[type], body.count >= count * 4 else { return false }
        let v = Self.numbers(in: body, count: count)

        switch type {
        case .welcome:
            return v[0] == Self.version
        case .surfaces:
            return receiveSurfaces(set: v[0], count: Int(v[3]))
        case .frame:
            guard v[0] == surfaceSet, surfaces.indices.contains(Int(v[1])) else { return false }
            show(surfaces[Int(v[1])], set: v[0], index: v[1])
        case .pointer:
            let pointer = QEMUPointer(width: Int(v[0]), height: Int(v[1]), hotX: Int(Int32(bitPattern: v[2])),
                                      hotY: Int(Int32(bitPattern: v[3])), pixels: Data(body.dropFirst(16)))
            guard pointer.pixels.count == pointer.width * pointer.height * 4 else { return false }
            tell { $0.display(pointer: pointer) }
        case .pointerAt:
            let point = CGPoint(x: Int(Int32(bitPattern: v[0])), y: Int(Int32(bitPattern: v[1])))
            tell { $0.display(pointerAt: point, visible: v[2] != 0) }
        case .mouseMode:
            tell { $0.display(takesPositions: v[0] != 0) }
        case .clipboardRequest:
            tell { $0.displayWantsClipboard() }
        case .guestClipboard:
            let text = Self.text(fromGuest: body)
            tell { $0.display(copied: text) }
        }
        return true
    }

    private func tell(_ action: @escaping @MainActor (QEMUDisplayConnectionDelegate) -> Void) {
        DispatchQueue.main.async { [weak delegate] in
            MainActor.assumeIsolated { if let delegate { action(delegate) } }
        }
    }

    private func show(_ surface: IOSurface, set: UInt32, index: UInt32) {
        let shown: @Sendable () -> Void = { [weak self] in
            guard let self, let old = self.current.replace(with: (set, index)) else { return }
            self.send(.frameDone, [old.set, old.index])
        }
        tell { $0.display(shows: surface, shown: shown) }
    }

    // MARK: Surfaces

    /// They were sent before the message that announces them.
    private func receiveSurfaces(set: UInt32, count: Int) -> Bool {
        guard (1...16).contains(count) else { return false }
        var received: [Int: IOSurface] = [:]
        while received.count < count {
            guard let (id, surface) = receiveSurface() else { return false }
            // Others are of a set that is gone already
            let index = id - Int(set) * count
            if (0 ..< count).contains(index) { received[index] = surface }
        }
        surfaces = (0 ..< count).compactMap { received[$0] }
        surfaceSet = set
        return surfaces.count == count
    }

    private func receiveSurface() -> (id: Int, surface: IOSurface)? {
        // struct SurfaceMessage in vmctl.m, and room for the kernel's trailer
        let headerSize = MemoryLayout<mach_msg_header_t>.size
        let size = 256
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8)
        defer { buffer.deallocate() }
        let header = buffer.bindMemory(to: mach_msg_header_t.self, capacity: 1)
        guard mach_msg(header, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, mach_msg_size_t(size), port, 2000,
                       mach_port_name_t(MACH_PORT_NULL)) == KERN_SUCCESS else { return nil }
        let raw = UnsafeRawPointer(header)
        guard header.pointee.msgh_bits & 0x8000_0000 != 0,       // has ports
              raw.load(fromByteOffset: headerSize, as: UInt32.self) == 1 else {
            mach_msg_destroy(header)
            return nil
        }
        let surfacePort = raw.load(fromByteOffset: headerSize + 4, as: mach_port_t.self)
        defer { mach_port_deallocate(mach_task_self_, surfacePort) }
        guard let surface = IOSurfaceLookupFromMachPort(surfacePort) else { return nil }
        return (Int(header.pointee.msgh_id), unsafeBitCast(surface, to: IOSurface.self))
    }
}

/// From <servers/bootstrap.h>, which Swift's Darwin module leaves out
@_silgen_name("bootstrap_check_in")
private func bootstrapCheckIn(_ bootstrap: mach_port_t, _ name: UnsafePointer<CChar>,
                              _ port: UnsafeMutablePointer<mach_port_t>) -> kern_return_t
