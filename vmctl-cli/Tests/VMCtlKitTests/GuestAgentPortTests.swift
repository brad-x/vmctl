#if os(macOS)
import Virtualization
import XCTest
@testable import VMCtlKit

/// The guest agent's port of a Virtualization VM, with a made-up agent
final class GuestAgentPortTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: "/tmp/vmctl-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: directory) }

    private var socket: String { directory.appendingPathComponent(GuestAgentPort.socketFile).path }

    func testWithoutAnAgentClientsAreTurnedAway() throws {
        let port = GuestAgentPort()
        try port.listen(in: directory)
        let start = Date()
        XCTAssertThrowsError(try QEMUGuestAgent(socket: socket).ipAddresses())
        XCTAssertLessThan(Date().timeIntervalSince(start), 1, "it doesn't wait for an answer")
        port.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: socket))
    }

    func testAddressesFromTheAgent() throws {
        let port = GuestAgentPort()
        try port.listen(in: directory)
        port.changed(GuestAgentPort.name, isOpen: true)
        let attachment = try XCTUnwrap(port.configuration.attachment as? VZFileHandleSerialPortAttachment)
        let guest = LineConnection(try XCTUnwrap(attachment.fileHandleForReading),
                                   writingTo: try XCTUnwrap(attachment.fileHandleForWriting))
        // An answer that an earlier client didn't wait for
        try guest.send(["return": 5])
        Thread.detachNewThread {
            while let request = try? guest.receive() {
                if request["execute"] as? String == "guest-sync" {
                    try? guest.send(["return": (request["arguments"] as? [String: Any])?["id"] ?? 0])
                } else {
                    try? guest.send(["return": [["name": "eth0", "hardware-address": "52:54:00:00:00:01",
                                                 "ip-addresses": [["ip-address": "10.0.4.7"]]]]])
                }
            }
        }
        // One after the other, as when both the app and the command ask
        for _ in 1...3 {
            XCTAssertEqual(try QEMUGuestAgent(socket: socket).ipAddresses(), ["52:54:00:00:00:01": "10.0.4.7"])
        }
        port.stop()
    }

    func testAProgramThatIgnoresTheRequestToEnd() throws {
        let program = Process()
        let ready = Pipe()
        program.executableURL = URL(fileURLWithPath: "/bin/sh")
        program.arguments = ["-c", "trap '' TERM; echo ready; while :; do sleep 0.1; done"]
        program.standardOutput = ready
        try program.run()
        _ = ready.fileHandleForReading.availableData
        program.end()
        program.waitUntilExit()
        XCTAssertEqual(program.terminationReason, .uncaughtSignal)
        XCTAssertEqual(program.terminationStatus, SIGKILL)
    }
}
#endif

#if os(macOS)
final class ClipboardTests: XCTestCase {
    func testTextFromAGuest() {
        XCTAssertEqual(QEMUDisplayConnection.text(fromGuest: Data("a\r\nb\0".utf8)), "a\nb")
        XCTAssertEqual(QEMUDisplayConnection.text(fromGuest: Data("Grüße\n".utf8)), "Grüße\n")
        XCTAssertEqual(QEMUDisplayConnection.text(fromGuest: Data()), "")
    }

    func testCharacterDevicesInQEMUsHelp() {
        let help = "Available chardev backend types: \n  qemu-vdagent\n  socket\n  stdio\n"
        XCTAssertEqual(QEMUProgram.displays(inHelp: help), ["qemu-vdagent", "socket", "stdio"])
    }
}
#endif
