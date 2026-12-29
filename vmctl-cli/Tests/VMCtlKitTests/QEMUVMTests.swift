import Foundation
import XCTest
@testable import VMCtlKit

/// Finding QEMU VMs, whether they run, and the programs beside them
final class QEMUVMTests: XCTestCase {
    private var home: URL!

    override func setUpWithError() throws {
        // Short: a socket's path can only be about 100 characters long
        home = URL(fileURLWithPath: "/tmp/vmctl-\(UUID().uuidString.prefix(8))")
        setenv("VMCTL_HOME", home.path, 1)
        try addVM("Linux/Gentoo")
    }

    override func tearDownWithError() throws {
        unsetenv("VMCTL_HOME")
        try? FileManager.default.removeItem(at: home)
    }

    private func addVM(_ name: String, settings: String = "") throws {
        let directory = home.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try ("VM:\n  UUID: 1234\n" + settings)
            .write(to: directory.appendingPathComponent("vm.yml"), atomically: true, encoding: .utf8)
    }

    private func vm(_ name: String) throws -> QEMUVM {
        try XCTUnwrap(try VMCtl().findQEMUVM(name))
    }

    func testFindByPathOrName() throws {
        XCTAssertEqual(try vm("Linux/Gentoo").name, "Linux/Gentoo")
        XCTAssertEqual(try vm("Gentoo").name, "Linux/Gentoo")
        XCTAssertNil(try VMCtl().findQEMUVM("Debian"))

        try addVM("Old/Gentoo")
        XCTAssertThrowsError(try VMCtl().findQEMUVM("Gentoo"), "two VMs are called that")
        XCTAssertEqual(try vm("Old/Gentoo").name, "Old/Gentoo")
    }

    func testCPUCount() throws {
        try addVM("a", settings: "  CPU_TOPOLOGY: 4\n")
        try addVM("b", settings: "  CPU_TOPOLOGY: cpus=8,sockets=1,cores=8,threads=1\n")
        XCTAssertEqual(try vm("a").config.cpuCount, 4)
        XCTAssertEqual(try vm("b").config.cpuCount, 8)
        XCTAssertEqual(try vm("Gentoo").config.cpuCount, 1)
        try addVM("c", settings: "  CPU_TOPOLOGY: sockets=1,cores=4,threads=2\n")
        XCTAssertEqual(try vm("c").config.cpuCount, 8)
    }

    func testMemory() throws {
        for (text, megabytes) in [("2048", 2048), ("512M", 512), ("4G", 4096), ("1.5g", 1536), ("2048K", 2)] {
            try addVM("memory", settings: "  MEMORY_SIZE_MB: \(text)\n")
            XCTAssertEqual(try vm("memory").config.memoryMB, megabytes, text)
        }
        XCTAssertNil(try vm("Gentoo").config.memoryMB)
    }

    /// The PID file of a QEMU that crashed is still there, but not locked.
    func testLeftoverPIDFileMeansStopped() throws {
        let vm = try vm("Gentoo")
        try "4711\n".write(toFile: vm.path("vm.pid"), atomically: true, encoding: .utf8)
        XCTAssertEqual(vm.state, .stopped)
        XCTAssertThrowsError(try vm.stop())
    }

    func testStateOfARunningQEMU() throws {
        let vm = try vm("Gentoo")
        // Holds the lock as QEMU does, until its input ends
        let python = Process()
        python.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        python.arguments = ["python3", "-c", """
            import fcntl, sys
            f = open(sys.argv[1], "w"); fcntl.lockf(f, fcntl.LOCK_EX); print("ready", flush=True); sys.stdin.read()
            """, vm.path("vm.pid")]
        let input = Pipe(), output = Pipe()
        python.standardInput = input
        python.standardOutput = output
        try python.run()
        guard output.fileHandleForReading.availableData.count > 0 else {
            throw XCTSkip("no python3 here")
        }
        // Without its socket it's on its way out
        guard case .shuttingDown(let pid) = vm.state else { return XCTFail("\(vm.state)") }
        FileManager.default.createFile(atPath: vm.path("qmp.sock"), contents: nil)
        XCTAssertEqual(vm.state, .running(pid: pid))

        // Nobody answers at the socket, as when QEMU hangs
        try vm.turnOff(patience: 1)
        python.waitUntilExit()
        XCTAssertEqual(python.terminationReason, .uncaughtSignal)
        XCTAssertEqual(vm.state, .stopped)
        try input.fileHandleForWriting.close()
    }

    /// A QEMU that is busy with another client isn't one that shuts down.
    func testControlSocketThatIsBusyOrGone() throws {
        let vm = try vm("Gentoo")
        let socket = vm.path("qmp.sock")
        XCTAssertThrowsError(try QMPClient(socket: socket, timeout: 1)) { error in
            guard case QMPClient.Failure.shuttingDown = error else { return XCTFail("\(error)") }
        }
        // There, but nobody accepts connections
        FileManager.default.createFile(atPath: socket, contents: nil)
        XCTAssertThrowsError(try QMPClient(socket: socket, timeout: 1)) { error in
            guard case QMPClient.Failure.noAnswer = error else { return XCTFail("\(error)") }
        }
    }

    func testVirtiofsOptions() throws {
        try addVM("shares", settings: """
              MEMORY_SIZE_MB: 1G
              SHARES:
              - {TYPE: virtiofs, TAG: home, PATH: /home/me, READONLY: true, VIRTIOFSD: /bin/v,
                 GUEST_UID: 1000, HOST_UID: 501, XATTR: true}
            """)
        let vm = try vm("shares")
        let command = QEMUCommand(program: "", arguments: [], networkHelpers: [],
                                  bootOrder: .firmwareDecides, warnings: [])
        let helper = try XCTUnwrap(try vm.helpers(for: command, on: ThisComputer()).first)
        XCTAssertEqual(helper.program, "/bin/v")
        XCTAssertEqual(Array(helper.arguments.dropFirst(2)),
                       ["--shared-dir", "/home/me", "--sandbox", "none", "--readonly",
                        "--translate-uid", "map:1000:501:1", "--xattr"])
    }
}
