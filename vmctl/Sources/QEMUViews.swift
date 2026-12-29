import SwiftUI
import UniformTypeIdentifiers

// MARK: - Sidebar rows

/// A QEMU VM in the sidebar: its name without the folder.
struct QEMUSidebarRow: View {
    let vm: QEMUVMEntry
    @ObservedObject var qemu: QEMUManager
    /// Asks for a new name (the sidebar's prompt)
    var rename: () -> Void = {}

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(vm.isRunning ? Color.green : Color.gray.opacity(0.4))
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(vm.leafName)
                    .font(.system(size: 13))
            }
            Spacer()
            if vm.isExternal { ExternalQEMUBadge(program: vm.program) }
            HypervisorBadge(hypervisor: Hypervisor(vm), detail: vm.architecture)
        }
        .tag(vm.id)
        .padding(.vertical, 2)
        .draggable(vm.name)
        .contextMenu {
            if vm.isRunning {
                Button {
                    qemu.showDisplay(vm)
                } label: {
                    Label("Show Display", systemImage: "macwindow")
                }
                Button {
                    Task { await qemu.stop(vm.name) }
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                Button {
                    Task { await qemu.turnOff(vm.name) }
                } label: {
                    Label("Poweroff (Hard)", systemImage: "bolt.slash")
                }
            } else {
                Button {
                    Task { await qemu.start(vm.name, window: true) }
                } label: {
                    Label("Start", systemImage: "play.fill")
                }
            }
            Divider()
            Button {
                rename()
            } label: {
                Label("Rename…", systemImage: "pencil")
            }
            .disabled(vm.isRunning)
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([vm.vm.directory])
            } label: {
                Label("Show in Finder", systemImage: "folder")
            }
        }
    }
}

// MARK: - External QEMU

/// Beside the hypervisor's badge, for a VM whose window vmctl can't manage
struct ExternalQEMUBadge: View {
    let program: QEMUProgram?

    var body: some View {
        Text("EXTERNAL")
            .font(.system(size: 9, weight: .semibold))
            .foregroundColor(.purple)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(Color.purple.opacity(0.15), in: RoundedRectangle(cornerRadius: 3))
            .fixedSize()
            .help("Runs with \(program?.path ?? "another QEMU"), which shows the VM itself")
    }
}

/// Says what an external QEMU means for the VM
private struct ExternalQEMUNote: View {
    let program: QEMUProgram
    let vncPort: Int?

    private var consequence: String {
        if program.hasCocoa {
            return "It opens its own window, without vmctl's buttons, and closing that turns the VM off."
        }
        return "It can't open a window, so the VM is shown over VNC" + (vncPort.map { " on localhost:\($0)." } ?? ".")
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "arrow.up.forward.app")
            Text("**External QEMU** \(program.version ?? "") at \(program.path). \(consequence)")
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .font(.system(size: 12))
        .foregroundColor(.purple)
        .padding(.horizontal, 24)
        .padding(.vertical, 8)
        .background(Color.purple.opacity(0.08))
    }
}

// MARK: - Detail

struct QEMUDetailView: View {
    let vm: QEMUVMEntry
    @ObservedObject var qemu: QEMUManager

    @State private var enableGUI = true
    @State private var editMemory = ""
    @State private var editCPUType = ""
    @State private var editingCustomCPU = false
    @State private var editTopology = ""
    @State private var editGraphics = ""
    @State private var editGLDevice = ""
    @State private var options: QEMUChoices?
    @State private var graphicsOther = false
    @State private var preview: NSImage?
    @State private var hasInitialized = false
    @State private var editNets: [EditNet] = []
    @State private var editDisks: [EditDisk] = []
    @State private var editShares: [EditShare] = []
    @State private var confirmSecureBoot: Bool?

    struct EditNet: Identifiable, Equatable {
        let id = UUID()
        var mode: String
        var value: String       // subnet (shared) or interface (bridged)
        var mac: String?
        static func == (a: EditNet, b: EditNet) -> Bool {
            a.mode == b.mode && a.value == b.value && a.mac == b.mac
        }
    }
    struct EditDisk: Identifiable, Equatable {
        let id = UUID()
        var name: String
        var size: String?       // only for disks to create
        static func == (a: EditDisk, b: EditDisk) -> Bool { a.name == b.name && a.size == b.size }
    }
    struct EditShare: Identifiable, Equatable {
        let id = UUID()
        var share: QEMUShare
        static func == (a: EditShare, b: EditShare) -> Bool { a.share == b.share }
    }

    private var savedNets: [EditNet] {
        (vm.config.networks ?? []).map {
            EditNet(mode: $0.mode, value: ($0.mode == "bridged" ? $0.bridge : $0.subnet) ?? "", mac: $0.mac)
        }
    }
    private var savedDisks: [EditDisk] { (vm.config.disks ?? []).map { EditDisk(name: $0, size: nil) } }
    private var savedShares: [EditShare] { (vm.config.shares ?? []).map { EditShare(share: $0) } }

    private var isBusy: Bool { qemu.actionInProgress == vm.name }

    /// Whether the running VM has a QEMU window (a regular app process);
    /// started without one it has only the VNC console.
    private var runningWithWindow: Bool {
        if vm.hasOwnWindow { return true }
        guard let pid = vm.pid,
              let app = NSRunningApplication(processIdentifier: pid_t(pid)) else { return false }
        return app.activationPolicy == .regular
    }

    private var guiDefaultsKey: String { "qemu.window." + vm.name }

    private func initFields() {
        guard !hasInitialized else { return }
        hasInitialized = true
        enableGUI = UserDefaults.standard.object(forKey: guiDefaultsKey) as? Bool ?? true
        editMemory = vm.config.memorySize ?? ""
        editCPUType = vm.config.cpuType ?? ""
        editingCustomCPU = false
        editTopology = vm.config.cpuTopology ?? ""
        editGraphics = vm.config.graphicsDevice ?? ""
        editGLDevice = vm.config.gpu ?? ""
        editNets = savedNets
        editDisks = savedDisks
        editShares = savedShares
    }

    /// Save the settings that `change` sets.
    private func save(_ change: (inout QEMUSettings) -> Void) {
        var settings = QEMUSettings()
        change(&settings)
        Task { await qemu.perform(vm.name) { try $0.change(settings) { _ in } } }
    }

    private var graphicsIsGL: Bool { QEMUConfig.uses3D(graphicsDevice: editGraphics) }

    /// Window settings apply: the next start opens a window, or the running
    /// VM has one.
    private var showsWindow: Bool { vm.isRunning ? runningWithWindow : enableGUI && canShowWindow }

    private var vncDescription: String {
        guard let port = vm.config.vncPort else { return "VNC console" }
        return "localhost:\(port)  (display :\(port - 5900))"
    }

    private var firmwareName: String {
        switch vm.architecture {
        case "ppc", "ppc64": return "OpenBIOS"
        case "m68k": return "Macintosh ROM"
        default: return vm.config.firmwareType == "bios" ? "BIOS" : "UEFI"
        }
    }

    /// Secure Boot and TPM: UEFI x86_64 and aarch64 VMs.
    private var firmwareOptionsApply: Bool {
        vm.config.firmwareType != "bios"
            && (vm.architecture == "x86_64" || vm.architecture == "aarch64")
    }

    /// Whether the next start can open a window, rather than use VNC
    private var canShowWindow: Bool { vm.program?.hasWindow ?? true }

    private var retina: Binding<Bool> {
        Binding(get: { vm.config.usesRetina }, set: { on in Task { await qemu.setRetina(vm.name, on) } })
    }

    /// Only for QEMU's own window: vmctl's always shows the right pointer
    private var showsCursor: Binding<Bool> {
        Binding(get: { (vm.config.displayType ?? "").split(separator: ",").contains("show-cursor=on") },
                set: { on in
            save { $0.displayType = vm.config.displayType(setting: "show-cursor", to: on ? "on" : "off", kind: "cocoa") }
        })
    }

    private func loadOptions() async {
        guard let architecture = try? vm.config.architecture() else { return }
        let program = vm.config.customBinary
        let loaded = await inBackground { QEMUChoices(for: architecture, program: program) }
        options = loaded
        graphicsOther = !editGraphics.isEmpty
            && !loaded.graphicsDevices.contains { $0.value == editGraphics }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(vm.leafName)
                        .font(.title2.weight(.semibold))
                    Text(vm.folder.map { "QEMU · \($0)" } ?? "QEMU")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
                Spacer()
                headerControls
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .background(Color(nsColor: .controlBackgroundColor))

            Divider()

            if vm.isExternal, let program = vm.program {
                ExternalQEMUNote(program: program, vncPort: vm.config.vncPort)
                Divider()
            }

            ScrollView {
                DetailColumns {
                    if vm.isRunning {
                        previewSection
                        VMUsageSection(id: vm.id, isRunning: true, vcpus: vm.config.cpuCount,
                                       memoryMB: vm.config.memoryMB)
                    }
                    instanceSection
                    bootSection
                    opticalSection
                } right: {
                    displaySection
                    networkSection
                    diskSection
                    shareSection
                }
                .padding(24)
            }

            Spacer(minLength: 0)
        }
        .onAppear { initFields() }
        .onChange(of: vm.name) { _ in hasInitialized = false; initFields(); preview = nil }
        .task(id: vm.name + (vm.config.customBinary ?? "")) { await loadOptions() }
        .task(id: "\(vm.name)-\(vm.state)") { await previewLoop() }
        .alert(confirmSecureBoot == true ? "Turn on Secure Boot?" : "Turn off Secure Boot?",
               isPresented: Binding(get: { confirmSecureBoot != nil },
                                    set: { if !$0 { confirmSecureBoot = nil } })) {
            Button("Cancel", role: .cancel) { confirmSecureBoot = nil }
            Button(confirmSecureBoot == true ? "Turn On" : "Turn Off") {
                if let on = confirmSecureBoot { save { $0.secureBoot = on } }
                confirmSecureBoot = nil
            }
        } message: {
            Text("The VM's UEFI variables are replaced with the matching template (the old file is kept as efi_vars.fd.bak), which resets its boot entries.")
        }
    }

    // MARK: Header

    private var headerControls: some View {
        HStack(spacing: 12) {
            if vm.isRunning {
                if runningWithWindow {
                    Button {
                        qemu.showDisplay(vm)
                    } label: {
                        Label("Show Display", systemImage: "macwindow")
                    }
                    .controlSize(.large)
                }

                Menu {
                    Button("Reset") { Task { await qemu.reset(vm.name) } }
                    Button("Poweroff (Hard)") { Task { await qemu.turnOff(vm.name) } }
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                        .frame(minWidth: 70)
                } primaryAction: {
                    Task { await qemu.stop(vm.name) }
                }
                .controlSize(.large)
                .fixedSize()
                .disabled(isBusy || vm.isShuttingDown)
            } else {
                Button {
                    Task { await qemu.start(vm.name, window: enableGUI) }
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
                Text(vm.isShuttingDown ? "Shutting down" : vm.isRunning ? "Running" : "Stopped")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(vm.isRunning ? .green : .secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(vm.isRunning ? Color.green.opacity(0.1) : Color.secondary.opacity(0.08))
            )
        }
    }

    // MARK: Instance

    @ViewBuilder
    private var cpuModelRows: some View {
        let models = options?.cpuModels ?? [.init(label: "Default", value: "")]
        let isCustom = editingCustomCPU || !models.contains { $0.value == editCPUType }
        let savedCPU = vm.config.cpuType ?? ""

        GridRow {
            lbl("CPU model")
            choiceMenu(models, width: 220, other: true, otherLabel: "Custom…", selection: Binding(
                get: { isCustom ? Self.otherTag : editCPUType },
                set: { value in
                    editingCustomCPU = value == Self.otherTag
                    if !editingCustomCPU {
                        editCPUType = value
                        save { $0.cpuType = value }
                    }
                }))
        }
        if isCustom {
            GridRow {
                lbl("Custom CPU")
                if vm.isRunning {
                    Text(savedCPU)
                        .font(.system(size: 12))
                        .textSelection(.enabled)
                } else {
                    HStack {
                        TextField("CPU model and options", text: $editCPUType)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 260)
                        Button("Apply") { save { $0.cpuType = editCPUType } }
                            .disabled(editCPUType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                      || editCPUType == savedCPU)
                    }
                    .disabled(isBusy)
                }
            }
        }
    }

    /// Which QEMU runs the VM: vmctl's own, unless the user chose another
    private var programChoice: some View {
        HStack(spacing: 8) {
            Text(vm.config.customBinary ?? "Automatic")
                .font(.system(size: 12))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(vm.program.map { "\($0.path), version \($0.version ?? "unknown")" } ?? "No QEMU found")
            Button("Choose…") { chooseProgram() }
            if vm.config.customBinary != nil {
                Button("Reset") { save { $0.program = "" } }
                    .help("Use vmctl's own QEMU")
            }
        }
        .controlSize(.small)
        .disabled(vm.isRunning || isBusy)
    }

    private func chooseProgram() {
        let panel = NSOpenPanel()
        panel.message = "Choose a QEMU program for this VM: qemu-system-\(vm.architecture)"
        // Links stay links, so an upgrade of the package is used too
        panel.resolvesAliases = false
        panel.treatsFilePackagesAsDirectories = true
        let folders = ["/opt/local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        let current = vm.config.customBinary.map { URL(fileURLWithPath: $0).deletingLastPathComponent().path }
        panel.directoryURL = (current ?? folders.first { FileManager.default.fileExists(atPath: "\($0)/qemu-system-\(vm.architecture)") })
            .map { URL(fileURLWithPath: $0) }
        guard panel.runModal() == .OK, let file = panel.url else { return }
        save { $0.program = file.path }
    }

    private var instanceSection: some View {
        GroupBox("Instance") {
            VStack(alignment: .leading, spacing: 8) {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                    GridRow { lbl("Name"); Text(vm.name) }
                    GridRow { lbl("Architecture"); Text(vm.architecture) }
                    GridRow { lbl("QEMU"); programChoice }
                    GridRow {
                        lbl("Memory")
                        field($editMemory, width: 90, placeholder: "4G") {
                            save { $0.memorySize = editMemory }
                        }
                    }
                    GridRow {
                        lbl("CPUs")
                        field($editTopology, width: 90, placeholder: "4") {
                            save { $0.cpuTopology = editTopology }
                        }
                    }
                    cpuModelRows
                    if vm.hybridEngineApplies {
                        GridRow {
                            lbl("x86 engine")
                            Toggle("HybridHypervisor", isOn: Binding(
                                get: { vm.config.usesHybridEngine ?? false },
                                set: { on in save { $0.usesHybridEngine = on } }))
                                .toggleStyle(.checkbox)
                                .help("Run x86 code through the HybridHypervisor engine (qemu-hvdbt)")
                                .disabled(vm.isRunning || isBusy)
                        }
                    }
                    GridRow {
                        lbl("Clock")
                        Picker("", selection: Binding(
                            get: { vm.config.clock ?? "utc" },
                            set: { clock in save { $0.clock = clock } })) {
                            Text("UTC").tag("utc")
                            Text("Local time").tag("localtime")
                        }
                        .labelsHidden()
                        .fixedSize()
                        .help("The guest's hardware clock: UTC for Linux, BSD and most others; local time for Windows and classic Mac OS")
                        .disabled(vm.isRunning || isBusy)
                    }
                    if let pid = vm.pid {
                        GridRow { lbl("PID"); Text(String(pid)).monospacedDigit() }
                    }
                }
                stopToChangeNote
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
    }

    // MARK: Boot

    private var bootSection: some View {
        GroupBox("Boot") {
            VStack(alignment: .leading, spacing: 8) {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                    GridRow { lbl("Firmware"); Text(firmwareName) }
                    if firmwareOptionsApply {
                        GridRow {
                            lbl("Secure Boot")
                            Toggle("", isOn: Binding(
                                get: { vm.config.secureBoot ?? false },
                                set: { confirmSecureBoot = $0 }))
                                .toggleStyle(.checkbox)
                                .labelsHidden()
                                .disabled(vm.isRunning || isBusy)
                        }
                        GridRow {
                            lbl("TPM 2.0")
                            Toggle("", isOn: Binding(
                                get: { vm.config.tpm ?? false },
                                set: { on in save { $0.tpm = on } }))
                                .toggleStyle(.checkbox)
                                .labelsHidden()
                                .disabled(vm.isRunning || isBusy)
                        }
                    }
                }
                stopToChangeNote
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
    }

    // MARK: Display

    private var displaySection: some View {
        GroupBox("Display & Devices") {
            VStack(alignment: .leading, spacing: 8) {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                    GridRow {
                        lbl("Console")
                        if vm.isRunning {
                            Text(runningWithWindow ? (vm.isExternal ? "QEMU's own window" : "Window") : vncDescription)
                                .font(.system(size: 12))
                        } else {
                            Picker("", selection: Binding(get: { enableGUI && canShowWindow }, set: { enableGUI = $0 })) {
                                Text("Window").tag(true)
                                Text("VNC").tag(false)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 160)
                            .disabled(!canShowWindow)
                            .help("How the next start shows the VM")
                            .onChange(of: enableGUI) { v in
                                UserDefaults.standard.set(v, forKey: guiDefaultsKey)
                            }
                        }
                    }
                    if !showsWindow && !vm.isRunning {
                        GridRow {
                            lbl("VNC")
                            Text(vncDescription)
                                .font(.system(size: 12, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                    if showsWindow {
                        GridRow {
                            lbl("Display")
                            HStack(spacing: 16) {
                                if !vm.isExternal || vm.program?.hasRetina == true {
                                    // vmctl's window can change it at any time
                                    Toggle("Retina Mode", isOn: retina)
                                        .help("One guest pixel per screen pixel")
                                        .disabled(vm.isRunning && vm.isExternal)
                                }
                                if vm.isExternal {
                                    Toggle("Show Cursor", isOn: showsCursor)
                                        .disabled(vm.isRunning)
                                }
                            }
                            .toggleStyle(.checkbox)
                            .disabled(isBusy)
                        }
                    }
                    GridRow {
                        lbl("Graphics")
                        if let options {
                            VStack(alignment: .leading, spacing: 6) {
                                choiceMenu(options.graphicsDevices, width: 220, other: true, selection: Binding(
                                    get: { graphicsOther ? Self.otherTag : editGraphics },
                                    set: { v in
                                        if v == Self.otherTag {
                                            graphicsOther = true
                                        } else {
                                            graphicsOther = false
                                            editGraphics = v
                                            save { $0.graphicsDevice = v }
                                        }
                                    }))
                                if graphicsOther {
                                    field($editGraphics, width: 220, placeholder: "device,option=value") {
                                        save { $0.graphicsDevice = editGraphics }
                                    }
                                }
                            }
                        } else {
                            field($editGraphics, width: 200, placeholder: "default") {
                                save { $0.graphicsDevice = editGraphics }
                            }
                        }
                    }
                    if showsWindow && graphicsIsGL {
                        GridRow {
                            lbl("GL device")
                            if let options {
                                choiceMenu(options.gpus, width: 220, selection: Binding(
                                    get: { editGLDevice },
                                    set: { gpu in editGLDevice = gpu; save { $0.gpu = gpu } }))
                            } else {
                                field($editGLDevice, width: 200, placeholder: "any GPU") {
                                    save { $0.gpu = editGLDevice }
                                }
                            }
                        }
                    }
                    GridRow {
                        lbl("Pointer")
                        Toggle("USB tablet (absolute)", isOn: Binding(
                            get: { vm.config.usbTablet ?? false },
                            set: { on in save { $0.usbTablet = on } }))
                            .toggleStyle(.checkbox)
                            .disabled(vm.isRunning || isBusy)
                    }
                }
                stopToChangeNote
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
    }

    // MARK: Optical drives

    private var opticalSection: some View {
        let name = vm.name
        return OpticalDrivesSection(
            drives: vm.config.opticalDrives, bootSupported: vm.vm.discBootSupported,
            isRunning: vm.isRunning, isBusy: isBusy,
            actions: OpticalDriveActions(
                insert: { drive, disc in
                    try await QEMUManager.withVM(name) {
                        _ = try $0.insertDisc(disc, drive: drive, newDrive: false, boot: nil)
                    }
                },
                eject: { drive in try await QEMUManager.withVM(name) { _ = try $0.ejectDisc(drive: drive) } },
                add: {
                    try await QEMUManager.withVM(name) {
                        _ = try $0.insertDisc(nil, drive: nil, newDrive: true, boot: nil)
                    }
                },
                remove: { drive in try await QEMUManager.withVM(name) { _ = try $0.removeDrive(drive) } },
                boot: { drive in try await QEMUManager.withVM(name) { try $0.setBootDrive(drive) } }),
            perform: { action in
                Task { await qemu.perform(name, action) }
            })
    }

    // MARK: Preview

    private var previewSection: some View {
        GroupBox("Screen") {
            VStack(alignment: .leading) {
                if let preview {
                    Image(nsImage: preview)
                        .resizable()
                        .interpolation(.medium)
                        .aspectRatio(contentMode: .fit)
                        .frame(maxHeight: 260)
                        .cornerRadius(4)
                        .onTapGesture { qemu.showDisplay(vm) }
                        .help("Click to show the VM's window")
                } else {
                    Text("No picture yet")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
    }

    /// Refresh the screen preview every few seconds while the VM runs.
    private func previewLoop() async {
        guard vm.isRunning, !vm.isShuttingDown else { preview = nil; return }
        while !Task.isCancelled {
            if let img = await QEMUManager.screenshot(vm.name) { preview = img }
            try? await Task.sleep(nanoseconds: 5_000_000_000)
        }
    }

    // MARK: Network & storage

    private var locked: Bool { vm.isRunning || isBusy }

    /// For the sections without an apply bar
    @ViewBuilder private var stopToChangeNote: some View {
        if vm.isRunning {
            Text("Stop the VM to change these")
                .font(.system(size: 10))
                .foregroundColor(.secondary)
        }
    }

    private func applyBar(changed: Bool, apply: @escaping () -> Void,
                          revert: @escaping () -> Void, note: String) -> some View {
        HStack {
            Text(vm.isRunning ? "Stop the VM to change these" : note)
                .font(.system(size: 10))
                .foregroundColor(.secondary)
            Spacer()
            if changed {
                Button("Revert", action: revert)
                Button("Apply", action: apply)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private var networkSection: some View {
        GroupBox("Network Interfaces") {
            VStack(alignment: .leading, spacing: 8) {
                if editNets.isEmpty {
                    Text("No network").font(.system(size: 12)).foregroundColor(.secondary)
                }
                ForEach($editNets) { $net in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Picker("", selection: $net.mode) {
                                Text("Shared (NAT)").tag("shared")
                                Text("Bridged").tag("bridged")
                            }
                            .labelsHidden()
                            .frame(width: 130)
                            .onChange(of: net.mode) { mode in
                                net.value = mode == "bridged" ? "en0" : "192.168.105.0/24"
                            }
                            TextField(net.mode == "bridged" ? "Interface" : "Subnet", text: $net.value)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12, design: .monospaced))
                                .frame(maxWidth: 170)
                            Spacer()
                            Button {
                                editNets.removeAll { $0.id == net.id }
                            } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.plain)
                        }
                        .disabled(locked)
                        HStack(spacing: 8) {
                            Text(net.mac.map(macInGuest) ?? "new MAC")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(.secondary)
                                .textSelection(.enabled)
                            if vm.isRunning, let mac = net.mac {
                                IPAddressText(address: vm.addresses[macInGuest(mac)])
                            }
                            Spacer()
                            if vm.isRunning, let nic = editNets.firstIndex(where: { $0.id == net.id }) {
                                linkToggle(nic)
                            }
                        }
                    }
                }
                HStack {
                    Button {
                        editNets.append(EditNet(mode: "shared", value: "192.168.105.0/24", mac: nil))
                    } label: { Label("Add Interface", systemImage: "plus.circle") }
                    .disabled(locked || editNets.count >= maximumNetworks)
                    Spacer()
                }
                applyBar(changed: editNets != savedNets, apply: {
                    let networks = editNets.map {
                        QEMUNetwork(mode: $0.mode,
                                    subnet: $0.mode == "bridged" ? nil : $0.value,
                                    bridge: $0.mode == "bridged" ? $0.value : nil,
                                    mac: $0.mac ?? QEMUNetwork.randomMAC())
                    }
                    save { $0.networks = networks }
                }, revert: { editNets = savedNets },
                note: "Shared: vmnet NAT on that subnet. Bridged: onto a host interface (en0).")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
    }

    private var maximumNetworks: Int {
        (try? vm.config.architecture())?.maximumNetworks ?? .max
    }

    /// A Quadra changes the address: see macAddressInGuest.
    private func macInGuest(_ mac: String) -> String {
        (try? vm.config.architecture())?.macAddressInGuest(for: mac) ?? mac
    }

    /// Plug the NIC's cable in or out while the VM runs; not saved, so the
    /// next start has it connected again.
    private func linkToggle(_ nic: Int) -> some View {
        Toggle("Connected", isOn: Binding(
            get: { !vm.disconnectedNetworks.contains(nic) },
            set: { up in
                Task {
                    await qemu.perform(vm.name) { try $0.setLink(ofNetwork: nic, up: up) }
                }
            }))
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(isBusy || vm.isShuttingDown)
            .help("Connect or disconnect this interface until the VM stops")
    }

    private var diskSection: some View {
        GroupBox("Disks") {
            VStack(alignment: .leading, spacing: 8) {
                ForEach($editDisks) { $disk in
                    HStack(spacing: 8) {
                        Image(systemName: "internaldrive")
                        if disk.size == nil {
                            Text(disk.name).font(.system(size: 12))
                        } else {
                            TextField("Name", text: $disk.name)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 120)
                            TextField("Size", text: Binding(
                                get: { disk.size ?? "" }, set: { disk.size = $0 }))
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 60)
                            Text("new").font(.system(size: 10)).foregroundColor(.secondary)
                        }
                        Spacer()
                        Button {
                            editDisks.removeAll { $0.id == disk.id }
                        } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.plain)
                        .disabled(editDisks.count <= 1)
                    }
                    .disabled(locked)
                }
                Button {
                    editDisks.append(EditDisk(name: "disk\(editDisks.count)", size: "32G"))
                } label: { Label("Add Disk", systemImage: "plus.circle") }
                .disabled(locked)
                applyBar(changed: editDisks != savedDisks, apply: {
                    let disks = editDisks.map { QEMUDisk(name: $0.name, size: $0.size) }
                    save { $0.disks = disks }
                }, revert: { editDisks = savedDisks },
                note: "Removing a disk keeps its file in the VM folder.")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
    }

    private var shareSection: some View {
        GroupBox("Shared Folders (9p)") {
            VStack(alignment: .leading, spacing: 8) {
                if editShares.isEmpty {
                    Text("None").font(.system(size: 12)).foregroundColor(.secondary)
                }
                ForEach($editShares) { $sh in
                    HStack(spacing: 8) {
                        TextField("Tag", text: $sh.share.tag)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 80)
                        Text(sh.share.path.isEmpty ? "Choose a folder" : sh.share.path)
                            .font(.system(size: 11, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundColor(.secondary)
                        Button("…") {
                            if let path = chooseFolder() { sh.share.path = path }
                        }
                        Toggle("RO", isOn: Binding(
                            get: { sh.share.readOnly ?? false }, set: { sh.share.readOnly = $0 }))
                            .toggleStyle(.checkbox)
                            .help("Read-only")
                        Spacer()
                        Button {
                            editShares.removeAll { $0.id == sh.id }
                        } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.plain)
                    }
                    .disabled(locked)
                }
                Button {
                    if let path = chooseFolder() {
                        editShares.append(EditShare(
                            share: QEMUShare(tag: "share\(editShares.count)", path: path)))
                    }
                } label: { Label("Add Folder…", systemImage: "plus.circle") }
                .disabled(locked)
                applyBar(changed: editShares != savedShares, apply: {
                    let shares = editShares.map(\.share)
                    save { $0.shares = shares }
                }, revert: { editShares = savedShares },
                note: "Guest: mount -t 9p -o trans=virtio TAG /mnt")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
    }

    private func chooseFolder() -> String? {
        let p = NSOpenPanel()
        p.canChooseFiles = false
        p.canChooseDirectories = true
        p.allowsMultipleSelection = false
        return p.runModal() == .OK ? p.url?.path : nil
    }

    // MARK: Helpers

    private func lbl(_ s: String) -> some View {
        Text(s)
            .font(.system(size: 12))
            .foregroundColor(.secondary)
            .gridColumnAlignment(.trailing)
    }

    private static let otherTag = "\u{1}other"

    /// A popup menu of choices. A saved value that isn't among them
    /// (another host's GPU, a hand-edited vm.yml) stays as its own item.
    private func choiceMenu(_ choices: [QEMUChoices.Choice], width: CGFloat, other: Bool = false,
                            otherLabel: String = "Other…", selection: Binding<String>) -> some View {
        let current = selection.wrappedValue
        let unlisted = current != Self.otherTag && !choices.contains { $0.value == current }
        return Picker("", selection: selection) {
            ForEach(choices, id: \.self) { Text($0.label).tag($0.value) }
            if unlisted { Text(current).tag(current) }
            if other {
                Divider()
                Text(otherLabel).tag(Self.otherTag)
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .frame(width: width, alignment: .leading)
        .disabled(vm.isRunning || isBusy)
    }

    /// A text field that saves on Return; read-only while the VM runs.
    @ViewBuilder
    private func field(_ text: Binding<String>, width: CGFloat, placeholder: String,
                       onSubmit: @escaping () -> Void) -> some View {
        if vm.isRunning {
            Text(text.wrappedValue.isEmpty ? placeholder : text.wrappedValue)
                .font(.system(size: 12))
        } else {
            TextField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
                .frame(width: width)
                .onSubmit(onSubmit)
        }
    }
}

// MARK: - Create

struct QEMUCreateView: View {
    @ObservedObject var qemu: QEMUManager
    @Binding var selection: String?
    /// The folders under ~/.vmctl
    var folders: [String] = []
    /// Back to choosing the kind of VM
    var onBack: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    private static let hostArch = Host.architecture.rawValue

    private enum OSProfile: String, CaseIterable {
        case windows = "Windows"
        case linux = "Linux"
        case linuxForIntel = "Linux for Intel Processors"
        case windowsForIntel = "Windows for Intel Processors"
        case other = "Other"

        var isWindows: Bool { self == .windows || self == .windowsForIntel }

        var isIntelGuestProfile: Bool {
            self == .linuxForIntel || self == .windowsForIntel
        }

        static func available(on hostArchitecture: String) -> [Self] {
            allCases.filter { !$0.isIntelGuestProfile || hostArchitecture == "aarch64" }
        }

        func architecture(on hostArchitecture: String) -> String {
            isIntelGuestProfile ? "x86_64" : hostArchitecture
        }

        func cpuType(on hostArchitecture: String) -> String {
            switch self {
            case .windows where hostArchitecture == "x86_64":
                "Skylake-Client,hv_relaxed,hv_spinlocks=0x1fff,hv_vapic,hv_time,+invtsc,-hypervisor"
            case .windowsForIntel:
                "Haswell-noTSX"
            default:
                ""
            }
        }
    }

    @State private var profile = OSProfile.other

    @State private var name = ""
    @State private var folder = ""
    @State private var architecture = QEMUCreateView.hostArch
    @State private var cpuType = ""
    @State private var cpus = "4"
    @State private var memory = "4"
    @State private var disk = "64"
    @State private var firmware = "efi"
    @State private var networkMode = "shared"
    @State private var subnet = "192.168.105.0/24"
    @State private var bridge = "en0"
    @State private var hvdbt = true
    @State private var secureBoot = false
    @State private var tpm = false
    @State private var isCreating = false
    @State private var errorMessage: String?

    private var hvdbtApplies: Bool {
        QEMUCreateView.hostArch == "aarch64" && architecture == "x86_64"
    }

    /// Secure Boot and TPM: UEFI x86_64 and aarch64 VMs
    private var uefi: Bool {
        architecture == "aarch64" || (architecture == "x86_64" && firmware == "efi")
    }

    private func applyProfile(_ profile: OSProfile) {
        architecture = profile.architecture(on: Self.hostArch)
        firmware = "efi"
        secureBoot = profile.isWindows
        tpm = profile.isWindows
        hvdbt = true
        cpuType = profile.cpuType(on: Self.hostArch)
    }

    private var isValid: Bool {
        let n = name.trimmingCharacters(in: .whitespaces)
        return !n.isEmpty && !n.contains("/") && !n.hasPrefix(".")
            && (Int(cpus) ?? 0) > 0 && (Int(memory) ?? 0) > 0 && (Int(disk) ?? 0) > 0
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Create QEMU Virtual Machine")
                    .font(.title3.weight(.semibold))
                Spacer()
            }
            .padding()

            Divider()

            Form {
                Section("Operating System") {
                    Picker("Profile", selection: $profile) {
                        ForEach(OSProfile.available(on: Self.hostArch), id: \.self) { profile in
                            Text(profile.rawValue).tag(profile)
                        }
                    }
                    .onChange(of: profile) { _, newProfile in applyProfile(newProfile) }
                }
                Section("Instance") {
                    TextField("Name", text: $name, prompt: Text("e.g. Debian"))
                    LabeledContent("Folder") {
                        FolderPicker(folders: folders, selection: $folder)
                    }
                    Picker("Architecture", selection: $architecture) {
                        Text("x86_64").tag("x86_64")
                        Text("aarch64").tag("aarch64")
                        Text("ppc (PowerMac)").tag("ppc")
                        Text("m68k (Quadra)").tag("m68k")
                    }
                    .disabled(profile != .other)
                    TextField("CPUs", text: $cpus)
                    if profile == .windowsForIntel {
                        LabeledContent("CPU model", value: cpuType)
                    } else {
                        TextField("CPU model and options", text: $cpuType, prompt: Text("Default"))
                    }
                    HStack {
                        TextField("Memory", text: $memory)
                        Text("GB").foregroundColor(.secondary)
                    }
                    HStack {
                        TextField("Disk", text: $disk)
                        Text("GB").foregroundColor(.secondary)
                    }
                    if architecture == "x86_64" {
                        Picker("Firmware", selection: $firmware) {
                            Text("UEFI").tag("efi")
                            Text("BIOS").tag("bios")
                        }
                    }
                    if hvdbtApplies && !profile.isWindows {
                        Toggle("HybridHypervisor x86 engine", isOn: $hvdbt)
                    }
                    if uefi {
                        Toggle("Secure Boot", isOn: $secureBoot)
                        Toggle("TPM 2.0", isOn: $tpm)
                    }
                }
                Section("Network") {
                    Picker("Mode", selection: $networkMode) {
                        Text("Shared (NAT)").tag("shared")
                        Text("Bridged").tag("bridged")
                        Text("None").tag("none")
                    }
                    if networkMode == "shared" {
                        TextField("Subnet", text: $subnet, prompt: Text("192.168.105.0/24"))
                    } else if networkMode == "bridged" {
                        TextField("Interface", text: $bridge)
                    }
                }
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .foregroundColor(.red)
                        .font(.system(size: 12))
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                if let onBack {
                    Button("Back", action: onBack)
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button {
                    create()
                } label: {
                    if isCreating {
                        ProgressView().controlSize(.small).padding(.horizontal, 8)
                    } else {
                        Text("Create")
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!isValid || isCreating)
            }
            .padding()
        }
        .frame(width: 440, height: 620)
    }

    private func create() {
        errorMessage = nil
        isCreating = true
        let leaf = name.trimmingCharacters(in: .whitespaces)
        let vmName = folder.isEmpty ? leaf : folder + "/" + leaf
        let settings = newSettings()
        Task {
            do {
                try await inBackground { _ = try VMCtl().createQEMUVM(vmName, settings) { _ in } }
                await qemu.refresh()
                selection = QEMUVMEntry.tag(for: vmName)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                isCreating = false
            }
        }
    }

    /// The settings that the form describes
    private func newSettings() -> QEMUSettings {
        var settings = QEMUSettings()
        settings.architecture = QEMUArchitecture(rawValue: architecture)
        settings.cpuTopology = cpus
        settings.cpuType = cpuType.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.memorySize = "\(memory)G"
        settings.disks = [QEMUDisk(name: "root", size: "\(disk)G")]
        if architecture == "x86_64" { settings.firmwareType = firmware }
        if hvdbtApplies { settings.usesHybridEngine = hvdbt }
        if uefi {
            settings.secureBoot = secureBoot
            settings.tpm = tpm
        }
        switch networkMode {
        case "shared":
            let network = subnet.isEmpty ? "192.168.105.0/24" : subnet
            settings.networks = [QEMUNetwork(mode: "shared", subnet: network, mac: QEMUNetwork.randomMAC())]
        case "bridged":
            settings.networks = [QEMUNetwork(mode: "bridged", bridge: bridge, mac: QEMUNetwork.randomMAC())]
        default:
            settings.networks = []
        }
        return settings
    }
}
