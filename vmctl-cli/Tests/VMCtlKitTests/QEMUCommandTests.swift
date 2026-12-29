import Foundation
import XCTest
import Yams
@testable import VMCtlKit

/// A made-up computer: a Mac with Apple silicon unless a test changes it
private struct FakeComputer: QEMUHost {
    var isMac = true
    var processor = "aarch64"
    var files: Set<String> = [
        "/opt/local/share/qemu/edk2-x86_64-code.fd",
        "/opt/local/share/qemu/edk2-aarch64-code.fd",
        "/opt/local/share/qemu/edk2-x86_64-secure-code.fd",
        "/opt/local/share/qemu/edk2-i386-secure-vars.fd",
    ]
    var devices: Set<String> = []
    var vmnetHelper: String? = "/opt/local/bin/vmnet-helper"
    /// As in vmctl.app, with its own QEMU
    var bundle: String?
    var bundledFirmware: String? { bundle.map { $0 + "/share/qemu" } }
    func isBundled(_ program: String) -> Bool { bundle.map { program.hasPrefix($0) } ?? false }
    var bridges: [String: String] = [:]
    /// What the QEMU can show VMs with; MacPorts' has the first few
    var displays: Set<String> = ["none", "cocoa", "sdl"]
    var knowsRetina = true
    func displays(of program: String) -> Set<String> { displays }
    var chardevs: Set<String> = []
    func hasChardev(_ kind: String, program: String) -> Bool { chardevs.contains(kind) }
    func qemuAcceptsDisplay(_ display: String, program: String) -> Bool {
        knowsRetina || !display.contains("retina=")
    }

    func fileExists(_ path: String) -> Bool { files.contains(path) }
    func findProgram(_ name: String) -> String? { (bundle ?? "/opt/local") + "/bin/" + name }
    func qemuHasDevice(_ device: String, program: String) -> Bool { devices.contains(device) }
    func deviceFile(forDisk path: String) -> String { path }
    func bridge(forSubnet subnet: String) -> String? { bridges[subnet] }
}

final class QEMUCommandTests: XCTestCase {
    private var directory: URL!
    private var disc: String!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vmctl-qemu-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        disc = directory.appendingPathComponent("a disc, with a comma.iso").path
        try Data().write(to: URL(fileURLWithPath: disc))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// The command for a VM with these lines in its vm.yml
    private func command(_ settings: String, window: Bool = false,
                         on computer: FakeComputer = FakeComputer()) throws -> QEMUCommand {
        var config = try YAMLDecoder().decode(QEMUConfig.self, from: "UUID: 1234\n" + settings)
        config.name = "Linux/Test VM"
        var builder = try QEMUCommandBuilder(config: config, directory: directory,
                                             showsWindow: window, host: computer)
        return try builder.build()
    }

    /// The values given for an option: values("-device", …)
    private func values(_ option: String, in command: QEMUCommand) -> [String] {
        zip(command.arguments, command.arguments.dropFirst()).filter { $0.0 == option }.map { $0.1 }
    }

    // MARK: The computer

    func testHypervisorOnlyForTheSameProcessor() throws {
        XCTAssertEqual(values("-cpu", in: try command("ARCHITECTURE: aarch64")), ["host"])
        XCTAssertEqual(values("-cpu", in: try command("ARCHITECTURE: x86_64")), ["Haswell-noTSX"])
        XCTAssertEqual(values("-cpu", in: try command("CPU_TYPE: max")), ["max"])
    }

    func testUnknownArchitecture() {
        XCTAssertThrowsError(try command("ARCHITECTURE: sparc"))
    }

    func testSecureBootOnAPC() throws {
        let settings = "FIRMWARE_TYPE: efi\nSECURE_BOOT: true"
        let onAppleSilicon = try command(settings)
        XCTAssertTrue(values("-M", in: onAppleSilicon)[0].hasSuffix(",smm=on"))
        XCTAssertTrue(values("-drive", in: onAppleSilicon).contains { $0.contains("secure-code.fd") })

        // Hypervisor.framework on Intel Macs has no System Management Mode
        var intelMac = FakeComputer(processor: "x86_64")
        let onIntel = try command(settings, on: intelMac)
        XCTAssertFalse(values("-M", in: onIntel)[0].contains("smm"))
        XCTAssertTrue(values("-drive", in: onIntel).contains { $0.contains("secure-code.fd") })

        // ... so the firmware made for that is taken, if it's there
        let firmware = "/opt/local/share/qemu/edk2-x86_64-secure-nosmm-code.fd"
        intelMac.files.insert(firmware)
        let withOurFirmware = try command(settings, on: intelMac)
        XCTAssertTrue(values("-drive", in: withOurFirmware).contains { $0.contains(firmware) })
        // Elsewhere it would only protect less
        let notNeeded = try command(settings, on: FakeComputer(files: intelMac.files))
        XCTAssertFalse(values("-drive", in: notNeeded).contains { $0.contains(firmware) })
    }

    func testMissingFirmware() {
        XCTAssertThrowsError(try command("ARCHITECTURE: aarch64", on: FakeComputer(files: [])))
    }

    func testCustomArgumentsAreWrittenAsInAShell() throws {
        let command = try command("""
            CUSTOM_ARGUMENTS:
            - -prom-env "boot-command=init-program go"
            """)
        XCTAssertEqual(Array(command.arguments.suffix(2)), ["-prom-env", "boot-command=init-program go"])
    }

    // MARK: Drives

    func testNoBootOrderUnlessADiscIsMarked() throws {
        let command = try command("DISKS: [root]\nCDROMS:\n- PATH: \"\(disc!)\"")
        XCTAssertFalse(command.arguments.contains { $0.contains("bootindex") })
        XCTAssertEqual(command.bootOrder, .firmwareDecides)
    }

    func testDiscToBootFromComesBeforeTheDisks() throws {
        let command = try command("DISKS: [root, data]\nCDROMS:\n- {}\n- PATH: \"\(disc!)\"\n  BOOT: true")
        let devices = values("-device", in: command)
        XCTAssertTrue(devices.contains("ide-cd,bus=ide.1,drive=cdrom1,bootindex=0"))
        XCTAssertTrue(devices.contains("virtio-blk-pci,drive=disk0,bootindex=1"))
        XCTAssertTrue(devices.contains("virtio-blk-pci,drive=disk1,bootindex=2"))
        // QEMU reads two commas as one
        XCTAssertTrue(values("-drive", in: command).contains { $0.hasSuffix("a disc,, with a comma.iso") })
    }

    func testDisksComeFirstAgainAfterADisc() throws {
        try Data().write(to: directory.appendingPathComponent(QEMUBootOrder.markerFile))
        let command = try command("DISKS: [root]\nCDROMS:\n- PATH: \"\(disc!)\"")
        let devices = values("-device", in: command)
        XCTAssertEqual(command.bootOrder, .disksAgain)
        XCTAssertTrue(devices.contains("virtio-blk-pci,drive=disk0,bootindex=1"))
        XCTAssertTrue(devices.contains("ide-cd,bus=ide.0,drive=cdrom0,bootindex=100"))
    }

    func testBootDiscIsPluggedInFirstOnARM() throws {
        let command = try command("""
            ARCHITECTURE: aarch64
            CDROMS:
            - {}
            - PATH: "\(disc!)"
              BOOT: true
            """)
        let drives = values("-device", in: command).filter { $0.hasPrefix("usb-storage") }
        XCTAssertTrue(drives[0].contains("cdrom1") && drives[0].hasSuffix("bootindex=0"))
    }

    func testMissingDiscLeavesTheDriveEmpty() throws {
        let command = try command("CDROMS:\n- PATH: /nowhere.iso\n  BOOT: true")
        XCTAssertTrue(values("-drive", in: command).contains("if=none,media=cdrom,id=cdrom0"))
        XCTAssertEqual(command.warnings.count, 1)
        XCTAssertEqual(command.bootOrder, .firmwareDecides)
    }

    // MARK: Networks

    private let sharedNetwork = """
        NETWORKS:
        - MODE: shared
          SUBNET: 10.40.0.0/16
          MAC: 52:54:00:00:00:01
        """

    func testSharedNetworkOnAMac() throws {
        let command = try command(sharedNetwork)
        XCTAssertEqual(command.networkHelpers.count, 1)
        XCTAssertEqual(command.networkHelpers[0].options,
                       ["--operation-mode", "shared", "--start-address", "10.40.0.1",
                        "--end-address", "10.40.255.254", "--subnet-mask", "255.255.0.0"])
        XCTAssertTrue(values("-netdev", in: command)[0].hasPrefix("dgram,id=net0"))
    }

    func testNetworkOnAMacWithoutTheHelper() throws {
        let command = try command(sharedNetwork, on: FakeComputer(vmnetHelper: nil))
        XCTAssertTrue(values("-netdev", in: command)[0].hasPrefix("vmnet-shared,id=net0"))
        XCTAssertEqual(command.warnings.count, 1)
    }

    /// Its network chip is on the board, and always has Apple's MAC addresses.
    func testNetworkOfAQuadra() throws {
        let quadra = try command("ARCHITECTURE: m68k\n" + sharedNetwork)
        XCTAssertEqual(values("-net", in: quadra),
                       ["nic,netdev=net0,model=dp83932,macaddr=08:00:07:00:00:01"])
        XCTAssertTrue(values("-netdev", in: quadra)[0].hasPrefix("dgram,id=net0"))
        XCTAssertFalse(values("-device", in: quadra).contains { $0.contains("net0") })

        let secondNetwork = "\n- {MODE: bridged, BRIDGE: en0, MAC: 52:54:00:00:00:02}"
        XCTAssertThrowsError(try command("ARCHITECTURE: m68k\n" + sharedNetwork + secondNetwork))
    }

    func testSharedNetworkOnLinux() throws {
        var computer = FakeComputer(isMac: false, processor: "x86_64")
        XCTAssertEqual(values("-netdev", in: try command(sharedNetwork, on: computer)),
                       ["user,id=net0,net=10.40.0.0/16,dhcpstart=10.40.0.1"])
        computer.bridges = ["10.40.0.0/16": "vm-br0"]
        XCTAssertEqual(values("-netdev", in: try command(sharedNetwork, on: computer)),
                       ["bridge,id=net0,br=vm-br0"])
    }

    func testOldNetworkSettingIsReported() throws {
        XCTAssertEqual(try command("NETWORK_MODE: shared").warnings.count, 1)
        XCTAssertEqual(try command("NETWORK_MODE: none").warnings.count, 0)
    }

    func testSubnets() throws {
        let subnet = try IPv4Subnet("192.168.9.64/27")
        XCTAssertEqual(subnet.firstAddress, "192.168.9.65")
        XCTAssertEqual(subnet.lastAddress, "192.168.9.94")
        XCTAssertEqual(subnet.mask, "255.255.255.224")
        for wrong in ["", "10.0.0.0", "10.0.0.1/24", "10.0.0/24", "10.0.0.256/24", "10.0.0.0/33"] {
            XCTAssertThrowsError(try IPv4Subnet(wrong), wrong)
        }
    }

    // MARK: Shares and display

    func testVirtiofsSharesNeedLinux() throws {
        let settings = "MEMORY_SIZE_MB: 2048\nSHARES:\n- {TYPE: virtiofs, TAG: home, PATH: /home}"
        XCTAssertThrowsError(try command(settings))
        let onLinux = try command(settings, on: FakeComputer(isMac: false))
        XCTAssertTrue(values("-object", in: onLinux)[0].contains("size=2048M"))
    }

    func test3DNeedsTheRightDisplay() throws {
        let settings = "GRAPHICS_DRIVER: virtio-vga-gl\nVNC_PORT: 5"
        XCTAssertEqual(values("-display", in: try command(settings, window: true)),
                       ["cocoa,show-cursor=off,gl=es"])
        let overVNC = try command(settings)
        XCTAssertEqual(values("-display", in: overVNC), ["vnc=:5"])
        XCTAssertEqual(overVNC.warnings.count, 1)
    }

    /// A QEMU with vmctl's display always gives its screen to vmctl's window
    func testOwnWindow() throws {
        let computer = FakeComputer(displays: ["none", "cocoa", "vmctl"])
        for setting in ["", "DISPLAY_TYPE: vmctl", "DISPLAY_TYPE: vmctl,retina=off", "DISPLAY_TYPE: sdl,window-close=off",
                        "DISPLAY_TYPE: cocoa,show-cursor=off,retina=off"] {
            let command = try command(setting + "\nGRAPHICS_DRIVER: virtio-vga-gl", window: true, on: computer)
            let display = values("-display", in: command)
            XCTAssertEqual(display.count, 1)
            XCTAssertTrue(display[0].hasPrefix("vmctl,socket=/"), display[0])
            XCTAssertTrue(display[0].hasSuffix("/display.sock,gl=es"), display[0])
            XCTAssertEqual(command.warnings, [])
        }
        XCTAssertEqual(values("-display", in: try command("VNC_PORT: 5", on: computer)), ["vnc=:5"])
        XCTAssertEqual(values("-display", in: try command("DISPLAY_TYPE: egl-headless", window: true, on: computer)),
                       ["egl-headless"])
    }

    /// Any other QEMU shows a VM itself, or over VNC if it can't
    func testExternalQEMU() throws {
        var computer = FakeComputer()
        func display(_ setting: String) throws -> [String] {
            values("-display", in: try command(setting + "\nVNC_PORT: 5", window: true, on: computer))
        }
        XCTAssertEqual(try display("DISPLAY_TYPE: vmctl,retina=off"), ["cocoa,show-cursor=off,retina=off"])
        XCTAssertEqual(try display("DISPLAY_TYPE: sdl,window-close=off"), ["cocoa,show-cursor=off"])
        XCTAssertEqual(try display("DISPLAY_TYPE: cocoa,show-cursor=on,retina=off"),
                       ["cocoa,show-cursor=on,retina=off"])
        computer.knowsRetina = false
        XCTAssertEqual(try display("DISPLAY_TYPE: cocoa,show-cursor=on,retina=off"), ["cocoa,show-cursor=on"])

        XCTAssertEqual(try display("DISPLAY_TYPE: vmctl,retina=off"), ["cocoa,show-cursor=off"])

        computer.displays = ["none", "gtk"]
        let overVNC = try command("DISPLAY_TYPE: vmctl\nVNC_PORT: 5", window: true, on: computer)
        XCTAssertEqual(values("-display", in: overVNC), ["vnc=:5"])
        XCTAssertEqual(overVNC.warnings.count, 1)
        XCTAssertTrue(overVNC.warnings[0].contains("localhost:5905"), overVNC.warnings[0])
    }

    func testChangingADisplayOption() throws {
        func changed(_ display: String, _ option: String, kind: String? = nil) throws -> String {
            let config = try YAMLDecoder().decode(QEMUConfig.self, from: "UUID: 1234\n" + display)
            return config.displayType(setting: option, to: "on", kind: kind)
        }
        XCTAssertEqual(try changed("", "retina"), "vmctl,retina=on")
        XCTAssertEqual(try changed("DISPLAY_TYPE: cocoa,retina=off,show-cursor=off", "retina"),
                       "cocoa,show-cursor=off,retina=on")
        XCTAssertEqual(try changed("DISPLAY_TYPE: vmctl,retina=off", "show-cursor", kind: "cocoa"),
                       "cocoa,retina=off,show-cursor=on")
    }

    func testLinuxKeepsItsDisplay() throws {
        let computer = FakeComputer(isMac: false)
        XCTAssertEqual(values("-display", in: try command("", window: true, on: computer)), ["gtk,show-cursor=off"])
        XCTAssertEqual(values("-display", in: try command("DISPLAY_TYPE: sdl", window: true, on: computer)), ["sdl"])
    }

    func testBundledQEMUBringsItsOwnFirmware() throws {
        var computer = FakeComputer()
        computer.bundle = "/Applications/vmctl.app/Contents/Resources/qemu"
        computer.files.insert(computer.bundle! + "/share/qemu/edk2-x86_64-code.fd")
        let command = try command("FIRMWARE_TYPE: efi", on: computer)
        XCTAssertEqual(command.program, computer.bundle! + "/bin/qemu-system-x86_64")
        XCTAssertTrue(command.arguments.contains { $0.contains(computer.bundle! + "/share/qemu/edk2-x86_64-code.fd") })
        let other = try self.command("QEMU_CUSTOM_BINARY: /opt/local/bin/qemu-system-x86_64", on: computer)
        XCTAssertEqual(other.program, "/opt/local/bin/qemu-system-x86_64")
    }

    func testReadingWhatAQEMUCanDo() {
        XCTAssertEqual(QEMUProgram.version(in: "QEMU emulator version 10.0.12\nCopyright (c)"), "10.0.12")
        XCTAssertNil(QEMUProgram.version(in: "qemu-img version 10.0.12"))
        let help = "Available display backend types:\nnone\ncocoa\nvmctl\n\nSome display backends support suboptions"
        XCTAssertEqual(QEMUProgram.displays(inHelp: help), ["none", "cocoa", "vmctl"])
        XCTAssertEqual(QEMUProgram.displays(inHelp: "something else"), [])
        XCTAssertTrue(QEMUProgram(path: "/q", version: nil, displays: ["cocoa"]).isExternal)
        XCTAssertFalse(QEMUProgram(path: "/q", version: nil, displays: ["cocoa", "vmctl"]).isExternal)
    }

    func testRetina() throws {
        for (display, retina) in [("vmctl", true), ("vmctl,retina=on", true), ("vmctl,retina=off", false),
                                  ("cocoa,show-cursor=off,retina=off", false)] {
            let config = try YAMLDecoder().decode(QEMUConfig.self, from: "UUID: 1234\nDISPLAY_TYPE: \(display)")
            XCTAssertEqual(config.usesRetina, retina, display)
        }
    }

    // MARK: Words

    func testShellWords() throws {
        XCTAssertEqual(try ShellWords.split(#"a 'b c' "d \"e\"" f\ g '' "#), ["a", "b c", "d \"e\"", "f g", ""])
        XCTAssertThrowsError(try ShellWords.split("it's"))
        for word in ["plain-1.2", "two words", "it's", "$HOME", ""] {
            XCTAssertEqual(try ShellWords.split(ShellWords.quote(word)), [word])
        }
    }
}
