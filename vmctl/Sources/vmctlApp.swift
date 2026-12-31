//
//  vmctlApp.swift
//  vmctl
//
//  Created by Brad Laue on 2026-02-24.
//

import SwiftUI

@main
struct vmctlApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        Window("vmctl", id: MainWindow.id) {
            ContentView(manager: delegate.manager, qemu: delegate.qemu)
        }
        // The delegate opens it. SwiftUI would leave it closed after some launches.
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .handlesExternalEvents(matching: [])        // or it opens for each VM that the command shows
        .commands { MainWindowCommands(delegate: delegate) }
    }
}

/// The window with the list of VMs. It can be closed while VMs have windows.
enum MainWindow {
    static let id = "main"
}

/// Window > Virtual Machines
private struct MainWindowCommands: Commands {
    let delegate: AppDelegate
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        // Only SwiftUI can open the window, and the Dock's click goes to the delegate
        let _ = delegate.openMainWindow = { openWindow(id: MainWindow.id) }
        CommandGroup(before: .windowList) {
            Button("Virtual Machines") { openWindow(id: MainWindow.id) }
                .keyboardShortcut("0")
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    // Here rather than in the main window, as VMs' windows need them without it
    let manager = VMManager()
    let qemu = QEMUManager()
    var openMainWindow: (() -> Void)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Not when the vmctl command only wants a VM's window
        if !CommandLine.arguments.contains(AppRequest.onlyVMWindow) { openMainWindow?() }
    }

    /// VMs keep running, and can be shown again
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// A click on the Dock icon. By itself, macOS would only open the main
    /// window if there is no other.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        let main = sender.windows.first { $0.identifier?.rawValue == MainWindow.id }
        if main?.isVisible != true { openMainWindow?() }
        return false
    }

    /// The vmctl command asks for the windows of VMs by their folders: see AppRequest
    func application(_ application: NSApplication, open urls: [URL]) {
        Task {
            for url in urls { await showDisplay(ofVMAt: url) }
        }
    }

    private func showDisplay(ofVMAt directory: URL) async {
        do {
            try await qemu.showDisplay(ofVMAt: directory)
        } catch {
            // The main window, which shows errors otherwise, may be closed
            let alert = NSAlert()
            alert.messageText = "vmctl can't show \"\(directory.lastPathComponent)\""
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }
}
