import Foundation
import ArgumentParser
import VMCtlKit

// Starting and stopping, on every platform and for all kinds of VM. Only macOS
// has Virtualization.framework VMs, and the options that are just for them.

struct Start: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Start a VM (runs in foreground with --gui, background otherwise)")

    @Argument(help: "VM name, with its folder if there are several (Linux/Gentoo)")
    var name: String

    @Flag(help: "Show the VM in a window (runs in foreground)")
    var gui = false

    @Flag(help: "With --gui: return once the VM runs (QEMU VMs)")
    var detach = false

    @Flag(help: .hidden)
    var foreground = false

    #if os(macOS)
    @Option(help: "Attach this disc image for this start only (see attach for one that stays)")
    var iso: String?

    @Option(help: "Display width in pixels (implies --gui)")
    var displayWidth: Int?

    @Option(help: "Display height in pixels (implies --gui)")
    var displayHeight: Int?
    #endif

    func run() throws {
        if let vm = try VMCtl().findQEMUVM(name) {
            #if os(macOS)
            guard iso == nil, displayWidth == nil, displayHeight == nil else {
                throw ValidationError("--iso and --display-… aren't for QEMU VMs: see attach")
            }
            #endif
            // With --foreground, the app or another vmctl started this one,
            // and takes care of the window.
            try startQEMUVM(vm, window: gui, opensWindow: gui && !foreground,
                            inBackground: !foreground && (detach || !gui))
            return
        }
        #if os(macOS)
        guard !detach else { throw ValidationError("--detach is for QEMU VMs") }
        try VirtualizationStart(name: name, iso: iso, gui: gui, displayWidth: displayWidth,
                                displayHeight: displayHeight, foreground: foreground).run()
        #else
        throw VMCtlError.vmNotFound(name)
        #endif
    }
}

struct Stop: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Shut a running VM down")

    @Argument(help: "VM name")
    var name: String

    @Flag(help: "Turn it off at once")
    var force = false

    @Option(help: """
        Seconds to wait for it to shut down before turning it off \
        (default: 120, Virtualization VMs 180)
        """)
    var timeout: Int?

    func run() throws {
        if let vm = try VMCtl().findQEMUVM(name) {
            try stopQEMUVM(vm, force: force, timeout: timeout ?? 120)
            return
        }
        #if os(macOS)
        try stopVirtualizationVM(name, force: force, timeout: timeout ?? 180)
        #else
        throw VMCtlError.vmNotFound(name)
        #endif
    }
}

struct Status: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show whether a VM runs, and its networks")

    @Argument(help: "VM name")
    var name: String

    #if os(macOS)
    @Flag(help: "Remove the state that a crashed VM left behind")
    var clean = false
    #endif

    func run() throws {
        if let vm = try VMCtl().findQEMUVM(name) {
            showStatus(of: vm)
            return
        }
        #if os(macOS)
        try showVirtualizationStatus(name, clean: clean)
        #else
        throw VMCtlError.vmNotFound(name)
        #endif
    }
}
