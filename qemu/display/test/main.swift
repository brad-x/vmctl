// Tests QEMU's -display vmctl without a window, with the app's own connection:
//   ./build-and-run SOCKET COMMAND...
// Commands, run in order:
//   shot=FILE.png   save the picture that would be on the screen now
//   fps=SECONDS     count frames
//   type=TEXT       letters, digits, spaces and \n
//   move=X,Y        put the pointer there      click
//   size=W,H        what the window's size would tell the guest
//   wait=SECONDS    reconnect    hold (keeps every frame) release
import AppKit
import IOSurface

@MainActor final class Client: QEMUDisplayConnectionDelegate {
    var surface: IOSurface?
    var size = CGSize.zero, frames = 0, pointers = 0, connected = true, holding = false, tablet = false
    var held: [@Sendable () -> Void] = []
    var gaps: [Double] = [], last = 0.0

    func display(shows surface: IOSurface, shown: @escaping @Sendable () -> Void) {
        self.surface = surface
        size = CGSize(width: surface.width, height: surface.height)
        frames += 1
        let now = ProcessInfo.processInfo.systemUptime
        if last > 0 { gaps.append(now - last) }
        last = now
        if holding { held.append(shown) } else { shown() }
    }
    func display(pointer: QEMUPointer) { pointers += 1 }
    func display(pointerAt point: CGPoint, visible: Bool) {}
    func display(takesPositions: Bool) { tablet = takesPositions }
    func displayDisconnected() { connected = false; print("disconnected") }

    func save(_ file: String) {
        guard let surface else { return print("no picture") }
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        let context = CGContext(data: surface.baseAddress, width: surface.width, height: surface.height,
                                bitsPerComponent: 8, bytesPerRow: surface.bytesPerRow,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info)!
        try? NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
            .write(to: URL(fileURLWithPath: file))
        print("\(file): \(surface.width)x\(surface.height)")
    }
}

let keys: [Character: UInt32] = {
    var keys: [Character: UInt32] = [" ": 57, "\n": 28, "-": 12, "/": 53, ".": 52]
    for (first, row) in [(2, "1234567890"), (16, "qwertyuiop"), (30, "asdfghjkl"), (44, "zxcvbnm")] {
        for (i, c) in row.enumerated() { keys[c] = UInt32(first + i) }
    }
    return keys
}()

@MainActor func wait(_ seconds: Double) {
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
}

@MainActor func run() throws {
    let socket = CommandLine.arguments[1]
    let client = Client()
    var connection = try QEMUDisplayConnection(to: socket, delegate: client)
    wait(0.5)
    for command in CommandLine.arguments.dropFirst(2) {
        let parts = command.split(separator: "=", maxSplits: 1).map(String.init)
        let value = parts.count > 1 ? parts[1] : ""
        let numbers = value.split(separator: ",").compactMap { Double($0) }
        switch parts[0] {
        case "shot": client.save(value)
        case "wait": wait(numbers[0])
        case "fps":
            client.frames = 0; client.gaps = []; client.last = 0
            wait(numbers[0])
            let gaps = client.gaps.sorted()
            print(String(format: "%.1f frames/s, gap median %.1f ms, 99%% %.1f ms, longest %.1f ms",
                         Double(client.frames) / numbers[0], (gaps.isEmpty ? 0 : gaps[gaps.count / 2]) * 1000,
                         (gaps.isEmpty ? 0 : gaps[gaps.count * 99 / 100]) * 1000, (gaps.last ?? 0) * 1000))
        case "type":
            for c in value.replacingOccurrences(of: "\\n", with: "\n") {
                guard let key = keys[c] else { continue }
                connection.key(key, down: true); wait(0.02)
                connection.key(key, down: false); wait(0.02)
            }
        case "move": connection.move(to: CGPoint(x: numbers[0], y: numbers[1]), in: client.size)
        case "click": connection.button(.left, down: true); wait(0.05); connection.button(.left, down: false)
        case "size":
            connection.windowChanged(pixels: CGSize(width: numbers[0], height: numbers[1]), millimetres: .zero, refreshRate: 60)
        case "reconnect":
            connection.close(); wait(0.2); client.surface = nil
            connection = try QEMUDisplayConnection(to: socket, delegate: client); wait(0.5)
            print("reconnected, picture: \(client.surface != nil)")
        case "hold": client.holding = true
        case "release": client.holding = false; client.held.forEach { $0() }; client.held = []
        default: print("unknown: \(command)")
        }
    }
    print("size \(Int(client.size.width))x\(Int(client.size.height)), tablet \(client.tablet), pointer shapes \(client.pointers)")
}
setvbuf(stdout, nil, _IOLBF, 0)
try MainActor.assumeIsolated(run)
