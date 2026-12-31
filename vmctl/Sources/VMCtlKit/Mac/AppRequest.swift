#if os(macOS)
import AppKit

/// What the vmctl command asks of the app. Windows of QEMU VMs are the app's,
/// so that they can be closed and opened again while the VM runs.
public enum AppRequest {
    /// Tells an app that has to start first not to open its main window
    public static let onlyVMWindow = "--only-vm-window"

    private static let bundleIdentifier = "com.brad-x.vmctl"

    /// Have the app show the window of a running VM. Starts the app if needed.
    /// - vmctl: the command line program
    public static func showWindow(of vm: QEMUVM, vmctl: URL) throws {
        guard vm.isRunning else { throw VMCtlError.vmNotRunning(vm.name) }
        guard vm.displaySocket != nil else {
            let vnc = vm.config.vncPort.map { " It may be shown over VNC, on localhost:\($0)." } ?? ""
            throw VMCtlError.configError("\(vm.name) runs without a window for vmctl.\(vnc)")
        }
        guard let app = app(for: vmctl) else { throw VMCtlError.configError("the vmctl app isn't installed") }

        let options = NSWorkspace.OpenConfiguration()
        options.arguments = [onlyVMWindow]
        options.environment = ProcessInfo.processInfo.environment.filter { $0.key.hasPrefix("VMCTL_") }

        let done = DispatchSemaphore(value: 0)
        var failure: Error?
        NSWorkspace.shared.open([vm.directory], withApplicationAt: app, configuration: options) { _, error in
            failure = error
            done.signal()
        }
        guard done.wait(timeout: .now() + 30) == .success else {
            throw VMCtlError.configError("the vmctl app doesn't answer")
        }
        if let failure { throw failure }
    }

    /// The app that the command is part of. MacPorts installs the two apart.
    static func app(for vmctl: URL) -> URL? {
        let bundle = vmctl.resolvingSymlinksInPath()
            .deletingLastPathComponent()    // MacOS
            .deletingLastPathComponent()    // Contents
            .deletingLastPathComponent()
        if bundle.pathExtension == "app" { return bundle }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier)
    }
}
#endif
