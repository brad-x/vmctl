import SwiftUI
import Combine
import UniformTypeIdentifiers
import Virtualization

// MARK: - ViewModel

@MainActor
class VMManager: ObservableObject {
    @Published var vms: [VMEntry] = []
    /// Folders under ~/.vmctl (empty ones too), shared with the QEMU VMs
    @Published var folders: [String] = []
    @Published var selectedVM: String?
    @Published var isLoading = false
    @Published var actionInProgress: String?
    @Published var lastError: String?
    /// What a Docker host's start is waiting for, if it needs a new system
    @Published var dockerProgress: DockerProgress?
    @Published var displayWindows: [String: NSWindow] = [:]

    /// Windows from stopped VMs — kept alive so VZVirtualMachineView and its
    /// Metal resources are never prematurely deallocated.
    private var retainedWindows: [NSWindow] = []

    /// Window delegates — must be retained for the lifetime of the window.
    private var windowDelegates: [String: VMWindowDelegate] = [:]
    fileprivate var clipboards: [String: SharedClipboard] = [:]
    private var toolbars: [String: VMWindowToolbar] = [:]

    /// The size of the screen that a VM was started with, if one was given
    private var displaySizes: [String: CGSize] = [:]

    private let vmctl = VMCtl()

    func refresh() async {
        isLoading = true
        lastError = nil
        defer { isLoading = false }
        do {
            vms = try vmctl.list()
            // Keeps the Docker host's LaunchAgent in step with its name and
            // path (cheap when nothing changed)
            vmctl.syncDockerAgent()
            let dirs = VMCtl.scan().folders
            if dirs != folders { folders = dirs }
        } catch {
            lastError = "Failed to list VMs: \(error.localizedDescription)"
        }
    }

    func start(_ name: String, gui: Bool = false,
               displayWidth: Int? = nil, displayHeight: Int? = nil) async {
        actionInProgress = name
        lastError = nil
        defer { actionInProgress = nil }
        do {
            if vms.first(where: { $0.name == name })?.isDocker == true {
                // Through its LaunchAgent when it has one
                defer { dockerProgress = nil }
                try await vmctl.startDocker(name: name) { progress in
                    Task { @MainActor in self.dockerProgress = progress }
                }
            } else {
                try await vmctl.start(name: name, gui: gui,
                                      displayWidth: displayWidth, displayHeight: displayHeight)
            }
            // Close display window when VM stops
            if let running = VMCtl.runningVMs[name] {
                running.onStopped = { [weak self] vmName in
                    self?.closeDisplay(vmName)
                    Task { await self?.refresh() }
                }
            }
            displaySizes[name] = displayWidth.flatMap { width in
                displayHeight.map { CGSize(width: width, height: $0) }
            }
            if gui {
                try? await Task.sleep(nanoseconds: 500_000_000)
                openDisplay(name)
            }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            await refresh()
        } catch {
            lastError = "Start failed: \(error.localizedDescription)"
        }
    }

    /// Run one change to a VM, showing progress and errors.
    func perform(_ name: String, _ action: @escaping () async throws -> Void) async {
        actionInProgress = name
        lastError = nil
        defer { actionInProgress = nil }
        var failure: String?
        do { try await action() } catch { failure = error.localizedDescription }
        await refresh()
        if let failure { lastError = failure }
    }

    func stop(_ name: String) async {
        actionInProgress = name
        lastError = nil
        defer { actionInProgress = nil }
        do {
            try await vmctl.stop(name: name)
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await refresh()
        } catch {
            lastError = "Stop failed: \(error.localizedDescription)"
        }
    }

    func forceStop(_ name: String) async {
        actionInProgress = name
        lastError = nil
        defer { actionInProgress = nil }
        do {
            try await vmctl.forceStop(name: name)
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await refresh()
        } catch {
            lastError = "Poweroff failed: \(error.localizedDescription)"
        }
    }

    func delete(_ name: String) async {
        actionInProgress = name
        lastError = nil
        defer { actionInProgress = nil }
        do {
            if let vm = vms.first(where: { $0.name == name }), vm.isRunning {
                try await vmctl.stop(name: name)
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
            let dir = try vmctl.resolveVMDir(name)
            try FileManager.default.removeItem(at: dir)
            closeDisplay(name)
            if selectedVM == name { selectedVM = nil }
            await refresh()
        } catch {
            lastError = "Delete failed: \(error.localizedDescription)"
        }
    }

    func openDisplay(_ name: String) {
        guard let running = VMCtl.runningVMs[name], running.hasDisplay else { return }
        if let existing = displayWindows[name], existing.isVisible {
            existing.makeKeyAndOrderFront(nil)
            return
        }
        let vmView = VZVirtualMachineView()
        vmView.virtualMachine = running.machine
        vmView.capturesSystemKeys = true
        vmView.automaticallyReconfiguresDisplay = !running.hasStaticResolution

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 540),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false
        )
        window.title = name
        window.contentView = vmView
        window.collectionBehavior = .fullScreenPrimary
        if let port = running.clipboard { shareClipboard(of: name, port) }
        toolbars[name] = VMWindowToolbar(kind: "vz", controls: controls(name, running, vmView), window: window)
        window.center()

        let delegate = VMWindowDelegate(vmName: name, manager: self)
        window.delegate = delegate
        windowDelegates[name] = delegate

        displayWindows[name] = window
        window.makeKeyAndOrderFront(nil)
    }

    func setClipboard(_ name: String, _ isOn: Bool) {
        clipboards[name]?.isOn = isOn
        do {
            try vmctl.setClipboard(name: name, isOn)
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func shareClipboard(of name: String, _ port: ClipboardPort) {
        let clipboard = SharedClipboard(isOn: vmctl.sharesClipboard(name: name))
        port.onGuestWantsText = { [weak clipboard] in clipboard?.guestWantsText() }
        port.onGuestCopied = { [weak clipboard] in clipboard?.guestCopied($0) }
        clipboard.connection = port
        clipboards[name] = clipboard
    }

    func displaySize(of name: String) -> CGSize? { displaySizes[name] }

    /// Turn a VM off and start it again, with its window where it was.
    /// Virtualization has no reset button.
    func restart(_ name: String) async throws {
        let frame = displayWindows[name]?.frame
        let size = displaySizes[name]
        try await vmctl.forceStop(name: name)
        // It's cleared away a moment later, and its window is closed then
        while VMCtl.runningVMs[name] != nil { try await Task.sleep(for: .milliseconds(100)) }
        await start(name, gui: true, displayWidth: size.map { Int($0.width) }, displayHeight: size.map { Int($0.height) })
        if let frame { displayWindows[name]?.setFrame(frame, display: true) }
    }

    /// Hide the display window. The VZVirtualMachineView, its window, and
    /// the RunningVM all stay alive — the Virtualization framework's internal
    /// Metal/GPU pipeline cannot safely tolerate early deallocation or
    /// detachment of any of these objects.
    func closeDisplay(_ name: String) {
        guard let window = displayWindows.removeValue(forKey: name) else { return }
        windowDelegates.removeValue(forKey: name)
        toolbars.removeValue(forKey: name)
        clipboards.removeValue(forKey: name)?.windowIsInFront = false
        if window.styleMask.contains(.fullScreen) {
            window.toggleFullScreen(nil)
            // Give the fullscreen animation time to complete before hiding
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                window.orderOut(nil)
                self.retainedWindows.append(window)
            }
        } else {
            window.orderOut(nil)
            retainedWindows.append(window)
        }
    }
}

// MARK: - VM Window Delegate

class VMWindowDelegate: NSObject, NSWindowDelegate {
    let vmName: String
    weak var manager: VMManager?

    init(vmName: String, manager: VMManager) {
        self.vmName = vmName
        self.manager = manager
    }

    func window(_ window: NSWindow, willUseFullScreenPresentationOptions
                proposedOptions: NSApplication.PresentationOptions = []) -> NSApplication.PresentationOptions {
        .fullScreenVM
    }

    func windowDidBecomeKey(_ notification: Notification) { shareClipboard(windowIsInFront: true) }
    func windowDidResignKey(_ notification: Notification) { shareClipboard(windowIsInFront: false) }

    private func shareClipboard(windowIsInFront: Bool) {
        MainActor.assumeIsolated { manager?.clipboards[vmName]?.windowIsInFront = windowIsInFront }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // If VM is no longer running, just hide the window
        guard let running = VMCtl.runningVMs[vmName], !running.didCleanup else {
            Task { @MainActor in
                self.manager?.closeDisplay(self.vmName)
            }
            return false
        }

        let alert = NSAlert()
        alert.messageText = "Shut down \"\(vmName)\"?"
        alert.informativeText = "The VM is still running. Choose how to stop it."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "ACPI Shutdown")
        alert.addButton(withTitle: "Poweroff (Hard)")
        alert.addButton(withTitle: "Cancel")

        let response = alert.runModal()
        switch response {
        case .alertFirstButtonReturn:
            Task { @MainActor in
                await self.manager?.stop(self.vmName)
            }
        case .alertSecondButtonReturn:
            Task { @MainActor in
                await self.manager?.forceStop(self.vmName)
            }
        default:
            break
        }
        return false
    }
}

// MARK: - Views

struct SidebarView: View {
    @ObservedObject var manager: VMManager
    @ObservedObject var qemu: QEMUManager
    @State private var vmToDelete: String?
    @State private var showDeleteConfirm = false
    @State private var vmToRename: SidebarVM?
    @State private var renameText = ""

    var body: some View {
        let library = VMLibrary(manager: manager, qemu: qemu)
        let vms = manager.vms.map(SidebarVM.vz) + qemu.vms.map(SidebarVM.qemu)
        List(selection: $manager.selectedVM) {
            FolderedSection(title: "Virtual Machines", vms: vms, folders: manager.folders,
                            library: library) { item in
                switch item {
                case .vz(let vm): vzRow(vm)
                case .qemu(let vm):
                    QEMUSidebarRow(vm: vm, qemu: qemu, rename: { askRename(item) })
                }
            }
        }
        .listStyle(.sidebar)
        .alert(vmToRename.map { "Rename \(displayName($0))" } ?? "",
               isPresented: Binding(get: { vmToRename != nil }, set: { if !$0 { vmToRename = nil } })) {
            TextField("Name", text: $renameText)
            Button("Cancel", role: .cancel) { vmToRename = nil }
            Button("Rename") { commitRename() }
        }
        .alert("Delete VM", isPresented: $showDeleteConfirm, presenting: vmToDelete) { name in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                Task { await manager.delete(name) }
            }
        } message: { name in
            Text("Are you sure you want to delete \"\(name)\"? This will permanently remove the VM directory and all disk images. This cannot be undone.")
        }
    }

    private func displayName(_ vm: SidebarVM) -> String {
        switch vm {
        case .vz(let entry): return entry.name
        case .qemu(let entry): return entry.leafName
        }
    }

    private func askRename(_ vm: SidebarVM) {
        renameText = displayName(vm)
        vmToRename = vm
    }

    private func commitRename() {
        let name = renameText.trimmingCharacters(in: .whitespaces)
        guard let vm = vmToRename, !name.isEmpty, !name.contains("/"), !name.hasPrefix("."),
              name != displayName(vm) else {
            vmToRename = nil
            return
        }
        vmToRename = nil
        Task { await VMLibrary(manager: manager, qemu: qemu).renameVM(vm, to: name) }
    }

    private func vzRow(_ vm: VMEntry) -> some View {
            HStack(spacing: 8) {
                Circle()
                    .fill(vm.isRunning ? Color.green : Color.gray.opacity(0.4))
                    .frame(width: 8, height: 8)
                Text(vm.name)
                    .font(.system(size: 13))
                Spacer()
                HypervisorBadge(hypervisor: vm.isDocker ? .docker : .vz)
            }
            .tag(vm.name)
            .padding(.vertical, 4)
            .draggable(VMLibrary.vzPrefix + vm.name)
            .contextMenu {
                if vm.isRunning {
                    Button {
                        Task { await manager.stop(vm.name) }
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                    }
                    if VMCtl.runningVMs[vm.name]?.hasDisplay == true {
                        Button {
                            manager.openDisplay(vm.name)
                        } label: {
                            Label("Show Display", systemImage: "macwindow")
                        }
                    }
                } else {
                    Button {
                        Task { await manager.start(vm.name, gui: true) }
                    } label: {
                        Label("Start", systemImage: "play.fill")
                    }
                }
                Divider()
                Button {
                    askRename(.vz(vm))
                } label: {
                    Label("Rename…", systemImage: "pencil")
                }
                .disabled(vm.isRunning)
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: vm.dir)])
                } label: {
                    Label("Show in Finder", systemImage: "folder")
                }
                Button(role: .destructive) {
                    vmToDelete = vm.name
                    showDeleteConfirm = true
                } label: {
                    Label("Delete…", systemImage: "trash")
                }
            }
    }
}

struct DetailView: View {
    let vm: VMEntry
    @ObservedObject var manager: VMManager
    @State private var enableGUI = true
    @State private var customResolution = false
    @State private var resWidth = "2560"
    @State private var resHeight = "1440"
    @State private var editCPUs = ""
    @State private var editMemory = ""
    @State private var memoryUnit = "GB"
    @State private var sharedFolders: [SharedFolderConfig] = []
    @State private var editNetworks: [NetworkConfig] = []
    @State private var hasInitialized = false

    private var isBusy: Bool { manager.actionInProgress == vm.name }

    private func initFields() {
        guard !hasInitialized else { return }
        hasInitialized = true
        editCPUs = vm.cpus.map(String.init) ?? ""
        if let mb = vm.memory_mb {
            if mb >= 1024 && mb % 1024 == 0 {
                editMemory = String(mb / 1024)
                memoryUnit = "GB"
            } else {
                editMemory = String(mb)
                memoryUnit = "MB"
            }
        }
        sharedFolders = vm.shared_folders ?? []
        if let cfg = try? VMCtl().loadConfig(
            URL(fileURLWithPath: vm.dir).appendingPathComponent("vm.yaml")
        ) {
            editNetworks = cfg.networks
        }
    }

    private func saveConfig() {
        guard let cpus = Int(editCPUs), cpus > 0,
              let memVal = Int(editMemory), memVal > 0 else { return }
        let memMB = memoryUnit == "GB" ? memVal * 1024 : memVal
        do {
            try VMCtl().updateConfig(name: vm.name, cpus: cpus, memoryMB: memMB)
            Task { await manager.refresh() }
        } catch {
            manager.lastError = "Failed to save config: \(error.localizedDescription)"
        }
    }

    private func filterNumeric(_ value: inout String) {
        value = value.filter { $0.isNumber }
    }

    private func saveSharedFolders() {
        do {
            try VMCtl().updateConfig(name: vm.name, sharedFolders: sharedFolders)
            Task { await manager.refresh() }
        } catch {
            manager.lastError = "Failed to save shared folders: \(error.localizedDescription)"
        }
    }

    private func saveNetworks() {
        do {
            try VMCtl().updateConfig(name: vm.name, networks: editNetworks)
            Task { await manager.refresh() }
        } catch {
            manager.lastError = "Failed to save network config: \(error.localizedDescription)"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Text(vm.name)
                    .font(.title2.weight(.semibold))
                Spacer()
                headerControls
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .background(Color(nsColor: .controlBackgroundColor))

            Divider()

            // Content
            ScrollView {
                // Two equal columns, as for QEMU VMs
                DetailColumns {
                    infoSection
                    if vm.isRunning {
                        VMUsageSection(id: vm.name, isRunning: true,
                                       vcpus: vm.cpus, memoryMB: vm.memory_mb)
                    }
                    if !vm.isDocker {
                        actionsSection
                        opticalSection
                    }
                } right: {
                    if vm.isDocker {
                        DockerSettingsSection(vm: vm, manager: manager)
                    } else {
                        sharedFoldersSection
                    }
                    networkSection
                }
                .padding(24)
            }

            Spacer(minLength: 0)
        }
        .onAppear { initFields() }
        .onChange(of: vm.name) { _ in hasInitialized = false; initFields() }
    }

    // MARK: - Header Controls

    private var headerControls: some View {
        HStack(spacing: 12) {
            if vm.isRunning {
                if VMCtl.runningVMs[vm.name]?.hasDisplay == true {
                    Button {
                        manager.openDisplay(vm.name)
                    } label: {
                        Label("Show Display", systemImage: "macwindow")
                    }
                    .controlSize(.large)
                }

                Button {
                    Task { await manager.stop(vm.name) }
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                        .frame(minWidth: 70)
                }
                .controlSize(.large)
                .tint(.red)
                .disabled(isBusy)
            } else {
                Button {
                    Task {
                        let w = customResolution ? Int(resWidth) : nil
                        let h = customResolution ? Int(resHeight) : nil
                        await manager.start(vm.name,
                            gui: enableGUI && !vm.isDocker,
                            displayWidth: w, displayHeight: h)
                    }
                } label: {
                    Label("Start", systemImage: "play.fill")
                        .frame(minWidth: 70)
                }
                .controlSize(.large)
                .tint(.green)
                .disabled(isBusy)
            }

            if isBusy { ProgressView().controlSize(.small) }

            HStack(spacing: 6) {
                Circle()
                    .fill(vm.isRunning ? Color.green : Color.secondary.opacity(0.3))
                    .frame(width: 8, height: 8)
                Text(vm.isRunning ? "Running" : "Stopped")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(vm.isRunning ? .green : .secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(vm.isRunning
                          ? Color.green.opacity(0.1)
                          : Color.secondary.opacity(0.08))
            )
        }
    }

    // MARK: - Instance Info

    private var infoSection: some View {
        GroupBox("Instance") {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                GridRow { lbl("Name"); Text(vm.name) }
                GridRow {
                    lbl("Status")
                    Text(vm.status.capitalized)
                        .foregroundColor(vm.isRunning ? .green : .secondary)
                }
                GridRow {
                    lbl("CPUs")
                    if vm.isRunning {
                        Text(vm.cpus.map(String.init) ?? "—")
                    } else {
                        TextField("", text: $editCPUs)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 60)
                            .onChange(of: editCPUs) { val in
                                var v = val; filterNumeric(&v); editCPUs = v
                            }
                            .onSubmit { saveConfig() }
                    }
                }
                GridRow {
                    lbl("Memory")
                    if vm.isRunning {
                        Text(vm.memoryFormatted)
                    } else {
                        HStack(spacing: 6) {
                            TextField("", text: $editMemory)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 80)
                                .onChange(of: editMemory) { val in
                                    var v = val; filterNumeric(&v); editMemory = v
                                }
                                .onSubmit { saveConfig() }
                            Picker("", selection: $memoryUnit) {
                                Text("MB").tag("MB")
                                Text("GB").tag("GB")
                            }
                            .frame(width: 65)
                            .onChange(of: memoryUnit) { _ in saveConfig() }
                        }
                    }
                }
                if let pid = vm.pid {
                    GridRow { lbl("PID"); Text("\(pid)").monospacedDigit() }
                }
                if let s = vm.started_at {
                    GridRow {
                        lbl("Started")
                        Text(s).font(.system(size: 12, design: .monospaced))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
    }

    // MARK: - Optical Drives

    private var opticalSection: some View {
        let name = vm.name
        return OpticalDrivesSection(
            drives: vm.cdroms, bootSupported: vm.cdrom_boot_supported,
            isRunning: vm.isRunning, isBusy: isBusy,
            actions: OpticalDriveActions(
                insert: { try await VMCtl().insertDisc(name: name, path: $1, drive: $0) },
                eject: { try await VMCtl().ejectDisc(name: name, drive: $0) },
                add: { try await VMCtl().insertDisc(name: name, path: nil, newDrive: true) },
                remove: { try await VMCtl().removeDrive(name: name, drive: $0) },
                boot: { try await VMCtl().setBootDrive(name: name, drive: $0) }),
            perform: { action in Task { await manager.perform(name, action) } })
    }

    // MARK: - Shared Folders

    private var sharedFoldersSection: some View {
        GroupBox("Shared Folders (VirtioFS)") {
            VStack(alignment: .leading, spacing: 8) {
                if sharedFolders.isEmpty {
                    Text("No shared folders configured")
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 40, alignment: .center)
                } else {
                    ForEach(Array(sharedFolders.enumerated()), id: \.offset) { idx, folder in
                        HStack(spacing: 8) {
                            Image(systemName: "folder.fill")
                                .foregroundColor(.secondary)
                                .frame(width: 16)
                            Text(folder.path)
                                .font(.system(size: 11, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text("Tag:")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(.secondary)
                            TextField("mount-tag", text: Binding(
                                get: { sharedFolders[idx].tag },
                                set: { sharedFolders[idx].tag = $0 }
                            ))
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11, design: .monospaced))
                            .frame(width: 120)
                            .onSubmit { saveSharedFolders() }
                            Button {
                                saveSharedFolders()
                            } label: {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(.green)
                            }
                            .buttonStyle(.plain)
                            .help("Save tag")
                            if !vm.isRunning {
                                Button(role: .destructive) {
                                    sharedFolders.remove(at: idx)
                                    saveSharedFolders()
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundColor(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 2)
                        if idx < sharedFolders.count - 1 { Divider() }
                    }
                }

                if !vm.isRunning {
                    Divider()
                    Button {
                        let panel = NSOpenPanel()
                        panel.canChooseFiles = false
                        panel.canChooseDirectories = true
                        panel.allowsMultipleSelection = true
                        if panel.runModal() == .OK {
                            for url in panel.urls {
                                let tag = url.lastPathComponent
                                    .lowercased()
                                    .replacingOccurrences(of: " ", with: "-")
                                if !sharedFolders.contains(where: { $0.path == url.path }) {
                                    sharedFolders.append(SharedFolderConfig(path: url.path, tag: tag))
                                }
                            }
                            saveSharedFolders()
                        }
                    } label: {
                        Label("Add Folder…", systemImage: "plus.circle")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
        .frame(minWidth: 300)
    }

    // MARK: - Network Interfaces

    private var networkSection: some View {
        GroupBox("Network Interfaces") {
            networkContent
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var networkContent: some View {
        if vm.isRunning {
            if vm.sortedInterfaces.isEmpty {
                Text("No interfaces configured")
                    .foregroundColor(.secondary)
                    .padding(8)
            } else {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                    GridRow {
                        Text("Interface").font(.caption.weight(.semibold)).foregroundColor(.secondary)
                        Text("MAC Address").font(.caption.weight(.semibold)).foregroundColor(.secondary)
                        Text("IP Address").font(.caption.weight(.semibold)).foregroundColor(.secondary)
                    }
                    Divider()
                    ForEach(vm.sortedInterfaces, id: \.name) { iface in
                        GridRow {
                            Text(iface.name)
                                .font(.system(size: 12, design: .monospaced))
                            Text(iface.mac)
                                .font(.system(size: 12, design: .monospaced))
                                .textSelection(.enabled)
                            IPAddressText(address: iface.ip)
                        }
                    }
                }
                .padding(8)
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                if editNetworks.isEmpty {
                    Text("No interfaces configured")
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 40, alignment: .center)
                }
                ForEach(Array(editNetworks.enumerated()), id: \.offset) { idx, net in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(net.name)
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            if let mac = vm.interfaces[net.name]?.mac {
                                Text(mac)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(.secondary)
                                    .textSelection(.enabled)
                            }
                            Spacer()
                            Button {
                                saveNetworks()
                            } label: {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(.green)
                            }
                            .buttonStyle(.plain)
                            .help("Save network config")
                            Button(role: .destructive) {
                                editNetworks.remove(at: idx)
                                for i in editNetworks.indices {
                                    editNetworks[i].name = "eth\(i)"
                                }
                                saveNetworks()
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(.secondary)
                            }
                            .buttonStyle(.plain)
                        }

                        Picker("Mode", selection: Binding(
                            get: { editNetworks[idx].mode },
                            set: { newMode in
                                editNetworks[idx].mode = newMode
                                if newMode == "shared" {
                                    editNetworks[idx].start_address = "10.0.4.10"
                                    editNetworks[idx].end_address = "10.0.4.200"
                                    editNetworks[idx].subnet_mask = "255.255.255.0"
                                    editNetworks[idx].interface = nil
                                } else {
                                    editNetworks[idx].start_address = nil
                                    editNetworks[idx].end_address = nil
                                    editNetworks[idx].subnet_mask = nil
                                    editNetworks[idx].interface = "en0"
                                }
                                saveNetworks()
                            }
                        )) {
                            Text("Shared (NAT)").tag("shared")
                            Text("Bridged").tag("bridged")
                        }
                        .pickerStyle(.segmented)

                        if net.mode == "shared" {
                            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                                GridRow {
                                    Text("Start IP")
                                        .font(.system(size: 11))
                                        .foregroundColor(.secondary)
                                        .frame(width: 70, alignment: .trailing)
                                    TextField("10.0.4.10", text: Binding(
                                        get: { editNetworks[idx].start_address ?? "" },
                                        set: { editNetworks[idx].start_address = $0 }
                                    ))
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 11, design: .monospaced))
                                    .onSubmit { saveNetworks() }
                                }
                                GridRow {
                                    Text("End IP")
                                        .font(.system(size: 11))
                                        .foregroundColor(.secondary)
                                        .frame(width: 70, alignment: .trailing)
                                    TextField("10.0.4.200", text: Binding(
                                        get: { editNetworks[idx].end_address ?? "" },
                                        set: { editNetworks[idx].end_address = $0 }
                                    ))
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 11, design: .monospaced))
                                    .onSubmit { saveNetworks() }
                                }
                                GridRow {
                                    Text("Mask")
                                        .font(.system(size: 11))
                                        .foregroundColor(.secondary)
                                        .frame(width: 70, alignment: .trailing)
                                    TextField("255.255.255.0", text: Binding(
                                        get: { editNetworks[idx].subnet_mask ?? "" },
                                        set: { editNetworks[idx].subnet_mask = $0 }
                                    ))
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 11, design: .monospaced))
                                    .onSubmit { saveNetworks() }
                                }
                            }
                        } else {
                            HStack {
                                Text("Interface")
                                    .font(.system(size: 11))
                                    .foregroundColor(.secondary)
                                TextField("Default: en0", text: Binding(
                                    get: { editNetworks[idx].interface ?? "" },
                                    set: { editNetworks[idx].interface = $0 }
                                ))
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 11, design: .monospaced))
                                .onSubmit { saveNetworks() }
                            }
                        }
                    }
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.05)))
                    if idx < editNetworks.count - 1 { Divider() }
                }

                Divider()
                Button {
                    editNetworks.append(NetworkConfig(
                        name: "eth\(editNetworks.count)",
                        mode: "shared",
                        start_address: "10.0.4.10",
                        end_address: "10.0.4.200",
                        subnet_mask: "255.255.255.0"
                    ))
                    saveNetworks()
                } label: {
                    Label("Add Interface", systemImage: "plus.circle")
                }
            }
            .padding(8)
        }
    }

    // MARK: - Actions

    private var actionsSection: some View {
        GroupBox("Launch Options") {
            VStack(alignment: .leading, spacing: 10) {
                if vm.isRunning {
                    HStack {
                        Text("VM is running")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                        Spacer()
                        refreshBtn
                    }
                } else {
                    HStack(spacing: 12) {
                        Toggle("GUI", isOn: $enableGUI)
                            .toggleStyle(.checkbox)
                        Spacer()
                        refreshBtn
                    }

                    if enableGUI {
                        HStack(spacing: 8) {
                            Toggle("Custom resolution", isOn: $customResolution)
                                .toggleStyle(.checkbox)
                            if customResolution {
                                TextField("W", text: $resWidth)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 12, design: .monospaced))
                                    .frame(width: 60)
                                    .onChange(of: resWidth) { val in
                                        var v = val; filterNumeric(&v); resWidth = v
                                    }
                                Text("×")
                                    .foregroundColor(.secondary)
                                TextField("H", text: $resHeight)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 12, design: .monospaced))
                                    .frame(width: 60)
                                    .onChange(of: resHeight) { val in
                                        var v = val; filterNumeric(&v); resHeight = v
                                    }
                                Text("px")
                                    .font(.system(size: 11))
                                    .foregroundColor(.secondary)
                            } else {
                                Text("Default: 1280×800 @Retina")
                                    .font(.system(size: 11))
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
    }

    // MARK: - Helpers

    private var refreshBtn: some View {
        Button {
            Task { await manager.refresh() }
        } label: {
            Label("Refresh", systemImage: "arrow.clockwise")
        }
        .controlSize(.large)
        .disabled(manager.isLoading)
    }

    private func lbl(_ t: String) -> some View {
        Text(t)
            .font(.system(size: 12, weight: .medium))
            .foregroundColor(.secondary)
            .frame(width: 70, alignment: .trailing)
    }
}

// MARK: - Empty Detail

struct EmptyDetailView: View {
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "desktopcomputer")
                .font(.system(size: 48))
                .foregroundColor(.secondary.opacity(0.4))
            Text("Select a VM")
                .font(.title3)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Create VM Sheet

struct CreateVMView: View {
    @ObservedObject var manager: VMManager
    /// Back to choosing the kind of VM
    var onBack: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var folder = ""
    @State private var cpus = "4"
    @State private var memory = "4"
    @State private var memoryUnit = "GB"
    @State private var disk = "64"
    @State private var diskUnit = "GB"
    @State private var networks: [NetworkConfig] = []
    @State private var isCreating = false
    @State private var errorMessage: String?

    private var nextIfName: String { "eth\(networks.count)" }

    private var isValid: Bool {
        let n = name.trimmingCharacters(in: .whitespaces)
        return !n.isEmpty && !n.contains("/") && !n.hasPrefix(".")
            && Int(cpus) != nil && Int(cpus)! > 0
            && Int(memory) != nil && Int(memory)! > 0
            && Int(disk) != nil && Int(disk)! > 0
            && !networks.isEmpty
    }

    private func filterNumeric(_ value: inout String) {
        value = value.filter { $0.isNumber }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Create Virtual Machine")
                    .font(.title3.weight(.semibold))
                Spacer()
            }
            .padding()

            Divider()

            Form {
                Section("Instance") {
                    HStack {
                        Text("Name")
                            .frame(width: 60, alignment: .trailing)
                        TextField("my-vm", text: $name)
                            .textFieldStyle(.roundedBorder)
                    }
                    HStack {
                        Text("Folder")
                            .frame(width: 60, alignment: .trailing)
                        FolderPicker(folders: manager.folders, selection: $folder)
                    }
                    HStack {
                        Text("CPUs")
                            .frame(width: 60, alignment: .trailing)
                        TextField("", text: $cpus)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 80)
                            .onChange(of: cpus) { val in
                                var v = val; filterNumeric(&v); cpus = v
                            }
                    }
                    HStack {
                        Text("Memory")
                            .frame(width: 60, alignment: .trailing)
                        TextField("", text: $memory)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 80)
                            .onChange(of: memory) { val in
                                var v = val; filterNumeric(&v); memory = v
                            }
                        Picker("", selection: $memoryUnit) {
                            Text("MB").tag("MB")
                            Text("GB").tag("GB")
                        }
                        .frame(width: 65)
                    }
                    HStack {
                        Text("Disk")
                            .frame(width: 60, alignment: .trailing)
                        TextField("", text: $disk)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 80)
                            .onChange(of: disk) { val in
                                var v = val; filterNumeric(&v); disk = v
                            }
                        Picker("", selection: $diskUnit) {
                            Text("GB").tag("GB")
                            Text("TB").tag("TB")
                        }
                        .frame(width: 65)
                    }
                }

                Section("Network") {
                    if networks.isEmpty {
                        Text("No interfaces configured")
                            .foregroundColor(.secondary)
                            .font(.system(size: 12))
                    }
                    ForEach(Array(networks.enumerated()), id: \.offset) { idx, net in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(net.name)
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                Spacer()
                                Button(role: .destructive) {
                                    networks.remove(at: idx)
                                    for i in networks.indices {
                                        networks[i].name = "eth\(i)"
                                    }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundColor(.secondary)
                                }
                                .buttonStyle(.plain)
                            }

                            Picker("Mode", selection: Binding(
                                get: { networks[idx].mode },
                                set: { newMode in
                                    networks[idx].mode = newMode
                                    if newMode == "shared" {
                                        networks[idx].start_address = "10.0.4.10"
                                        networks[idx].end_address = "10.0.4.200"
                                        networks[idx].subnet_mask = "255.255.255.0"
                                        networks[idx].interface = nil
                                    } else {
                                        networks[idx].start_address = nil
                                        networks[idx].end_address = nil
                                        networks[idx].subnet_mask = nil
                                        networks[idx].interface = ""
                                    }
                                }
                            )) {
                                Text("Shared (NAT)").tag("shared")
                                Text("Bridged").tag("bridged")
                            }
                            .pickerStyle(.segmented)

                            if net.mode == "shared" {
                                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                                    GridRow {
                                        Text("Start IP")
                                            .font(.system(size: 11))
                                            .foregroundColor(.secondary)
                                            .frame(width: 70, alignment: .trailing)
                                        TextField("10.0.4.10", text: Binding(
                                            get: { networks[idx].start_address ?? "" },
                                            set: { networks[idx].start_address = $0 }
                                        ))
                                        .textFieldStyle(.roundedBorder)
                                        .font(.system(size: 11, design: .monospaced))
                                    }
                                    GridRow {
                                        Text("End IP")
                                            .font(.system(size: 11))
                                            .foregroundColor(.secondary)
                                            .frame(width: 70, alignment: .trailing)
                                        TextField("10.0.4.200", text: Binding(
                                            get: { networks[idx].end_address ?? "" },
                                            set: { networks[idx].end_address = $0 }
                                        ))
                                        .textFieldStyle(.roundedBorder)
                                        .font(.system(size: 11, design: .monospaced))
                                    }
                                    GridRow {
                                        Text("Mask")
                                            .font(.system(size: 11))
                                            .foregroundColor(.secondary)
                                            .frame(width: 70, alignment: .trailing)
                                        TextField("255.255.255.0", text: Binding(
                                            get: { networks[idx].subnet_mask ?? "" },
                                            set: { networks[idx].subnet_mask = $0 }
                                        ))
                                        .textFieldStyle(.roundedBorder)
                                        .font(.system(size: 11, design: .monospaced))
                                    }
                                }
                            } else {
                                HStack {
                                    Text("Interface")
                                        .font(.system(size: 11))
                                        .foregroundColor(.secondary)
                                    TextField("Default: en0", text: Binding(
                                        get: { networks[idx].interface ?? "" },
                                        set: { networks[idx].interface = $0 }
                                    ))
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 11, design: .monospaced))
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }

                    Button {
                        networks.append(NetworkConfig(
                            name: nextIfName,
                            mode: "shared",
                            start_address: "10.0.4.10",
                            end_address: "10.0.4.200",
                            subnet_mask: "255.255.255.0"
                        ))
                    } label: {
                        Label("Add Interface", systemImage: "plus.circle")
                    }
                }

                if let err = errorMessage {
                    Section {
                        Label(err, systemImage: "exclamationmark.triangle.fill")
                            .foregroundColor(.red)
                            .font(.system(size: 12))
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)

            Divider()

            HStack {
                if let onBack {
                    Button("Back", action: onBack)
                }
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button {
                    createVM()
                } label: {
                    if isCreating {
                        ProgressView()
                            .controlSize(.small)
                            .padding(.horizontal, 8)
                    } else {
                        Text("Create")
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!isValid || isCreating)
            }
            .padding()
        }
        .frame(width: 420, height: 520)
    }

    private func createVM() {
        errorMessage = nil
        isCreating = true

        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        let cpuCount = Int(cpus) ?? 4
        let memStr = "\(memory)\(memoryUnit == "GB" ? "G" : "M")"
        let diskStr = "\(disk)\(diskUnit == "TB" ? "T" : "G")"

        let resolvedNetworks = networks.map { net -> NetworkConfig in
            var n = net
            if n.mode == "bridged" && (n.interface ?? "").isEmpty {
                n.interface = "en0"
            }
            return n
        }

        do {
            try VMCtl().create(
                name: trimmedName,
                cpus: cpuCount,
                memory: memStr,
                disk: diskStr,
                networks: resolvedNetworks,
                folder: folder
            )
            Task {
                await manager.refresh()
                manager.selectedVM = trimmedName
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
            isCreating = false
        }
    }
}

// MARK: - Content View

struct ContentView: View {
    @StateObject private var manager = VMManager()
    @StateObject private var qemu = QEMUManager()
    @State private var autoRefreshTask: Task<Void, Never>?
    @State private var missingDeps: [String] = []
    @State private var showMissingAlert = false
    @State private var showCreateSheet = false

    private func refreshAll() async {
        await manager.refresh()
        await qemu.refresh()
    }

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                SidebarView(manager: manager, qemu: qemu)
                Divider()
                UsageSummaryView()
                Divider()
                HStack {
                    Button {
                        showCreateSheet = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .buttonStyle(.plain)
                    .help("Create new VM")

                    Spacer()

                    Button {
                        Task { await refreshAll() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.plain)
                    .disabled(manager.isLoading)
                    .help("Refresh VM list")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .frame(minWidth: 250)
            // Room for a nested VM's name beside its hypervisor badge
            .navigationSplitViewColumnWidth(min: 250, ideal: 280)
        } detail: {
            if let vm = qemu.vm(tag: manager.selectedVM) {
                QEMUDetailView(vm: vm, qemu: qemu)
                    .id(vm.id)
            } else if let name = manager.selectedVM,
               let vm = manager.vms.first(where: { $0.name == name }) {
                DetailView(vm: vm, manager: manager)
                    .id(vm.name)
            } else {
                EmptyDetailView()
            }
        }
        .frame(minWidth: 750, minHeight: 450)
        .sheet(isPresented: $showCreateSheet) {
            NewVMSheet(manager: manager, qemu: qemu)
        }
        .task {
            // Keep the selection on a QEMU VM that moved (itself or its folder)
            qemu.onMoved = { [weak manager] old, new in
                guard let manager, let sel = manager.selectedVM,
                      sel.hasPrefix("qemu:") else { return }
                let name = String(sel.dropFirst("qemu:".count))
                if name == old {
                    manager.selectedVM = QEMUVMEntry.tag(for: new)
                } else if name.hasPrefix(old + "/") {
                    manager.selectedVM = QEMUVMEntry.tag(for: new + name.dropFirst(old.count))
                }
            }
            missingDeps = VMCtl.resolveDependencies()
            if !missingDeps.isEmpty {
                showMissingAlert = true
            }
            await refreshAll()
            if manager.selectedVM == nil {
                manager.selectedVM = manager.vms.first?.name ?? qemu.vms.first?.id
            }
        }
        .onAppear { startAutoRefresh() }
        .onDisappear { autoRefreshTask?.cancel() }
        .task {
            // CPU and memory, every 2 s while the window is open
            while !Task.isCancelled {
                let probes = manager.vms.compactMap(\.usageProbe) + qemu.vms.compactMap(\.usageProbe)
                await UsageMonitor.shared.sample(probes)
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
        .alert("Missing Dependencies", isPresented: $showMissingAlert) {
            Button("OK") {}
        } message: {
            Text("The following were not found:\n\n" + missingDeps.joined(separator: "\n") + "\n\nVM start will fail until these are installed.")
        }
        .overlay(alignment: .bottom) {
            if let err = manager.lastError {
                errorBanner(err) { manager.lastError = nil }
            } else if let err = qemu.lastError {
                errorBanner(err) { qemu.lastError = nil }
            }
        }
    }

    private func startAutoRefresh() {
        autoRefreshTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard !Task.isCancelled else { break }
                await refreshAll()
            }
        }
    }

    private func errorBanner(_ msg: String, dismiss: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.yellow)
            Text(msg)
                .font(.system(size: 12))
                .lineLimit(2)
            Spacer()
            Button("Dismiss") { dismiss() }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
        }
        .padding(10)
        .background(.ultraThinMaterial)
        .cornerRadius(8)
        .padding()
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

/// A detail view's sections in two independent columns, each a stack of
/// boxes filled top to bottom, so a box that grows never leaves a gap beside
/// the box next to it. Below `minWidth` the right column goes under the left.
struct DetailColumns<Left: View, Right: View>: View {
    @ViewBuilder let left: Left
    @ViewBuilder let right: Right
    var minWidth: CGFloat = 720

    @State private var width: CGFloat = 0

    var body: some View {
        let layout = width >= minWidth
            ? AnyLayout(HStackLayout(alignment: .top, spacing: 16))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: 24))
        layout {
            VStack(alignment: .leading, spacing: 24) { left }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .topLeading)
            VStack(alignment: .leading, spacing: 24) { right }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .topLeading)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
}

/// The IP address of a running guest, or why there is none to show
struct IPAddressText: View {
    let address: String?

    var body: some View {
        if let address {
            Text(address)
                .font(.system(size: 12, design: .monospaced))
                .textSelection(.enabled)
        } else {
            Label("IP unknown", systemImage: "questionmark.circle")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .help(VMEntry.unknownIPHelp)
        }
    }
}
