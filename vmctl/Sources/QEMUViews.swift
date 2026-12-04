import SwiftUI
import UniformTypeIdentifiers

// MARK: - Sidebar rows

/// A QEMU VM in the sidebar: leaf name, with its qemuctl folder
/// ("Classic" for "Classic/MacOS_9") underneath.
struct QEMUSidebarRow: View {
    let vm: QEMUVM
    @ObservedObject var qemu: QEMUManager

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(vm.isRunning ? Color.green : Color.gray.opacity(0.4))
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(vm.leafName)
                    .font(.system(size: 13))
                if let folder = vm.folder {
                    Text(folder)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
            }
            Spacer()
            Text(vm.architecture)
                .font(.system(size: 9, weight: .medium, design: .monospaced))
                .foregroundColor(.secondary)
        }
        .tag(vm.id)
        .padding(.vertical, 2)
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
                    Task { await qemu.hardStop(vm.name) }
                } label: {
                    Label("Poweroff (Hard)", systemImage: "bolt.slash")
                }
            } else {
                Button {
                    Task { await qemu.start(vm.name, gui: true) }
                } label: {
                    Label("Start", systemImage: "play.fill")
                }
            }
        }
    }
}

// MARK: - Detail

struct QEMUDetailView: View {
    let vm: QEMUVM
    @ObservedObject var qemu: QEMUManager

    @State private var enableGUI = true
    @State private var isoPath = ""
    @State private var editMemory = ""
    @State private var editCPUType = ""
    @State private var editTopology = ""
    @State private var editDisplay = ""
    @State private var editGraphics = ""
    @State private var editGLDevice = ""
    @State private var preview: NSImage?
    @State private var hasInitialized = false

    private var isBusy: Bool { qemu.actionInProgress == vm.name }

    /// Whether the running VM has a QEMU window (a regular app process);
    /// started without -g it has only the VNC console.
    private var runningWithWindow: Bool {
        guard let pid = vm.pid,
              let app = NSRunningApplication(processIdentifier: pid_t(pid)) else { return false }
        return app.activationPolicy == .regular
    }

    private var guiDefaultsKey: String { "qemu.window." + vm.name }

    private func initFields() {
        guard !hasInitialized else { return }
        hasInitialized = true
        enableGUI = UserDefaults.standard.object(forKey: guiDefaultsKey) as? Bool ?? true
        editMemory = vm.string("MEMORY_SIZE_MB") ?? ""
        editCPUType = vm.string("CPU_TYPE") ?? ""
        editTopology = vm.string("CPU_TOPOLOGY") ?? ""
        editDisplay = vm.string("DISPLAY_TYPE") ?? ""
        editGraphics = vm.string("GRAPHICS_DRIVER") ?? ""
        editGLDevice = vm.string("GL_DEVICE") ?? ""
    }

    /// Save one setting with `qemuctl edit`.
    private func save(_ flags: [String]) {
        Task { await qemu.perform(vm.name, settle: 0) { try await QEMUCtl.edit(vm.name, flags) } }
    }

    private var graphicsIsGL: Bool {
        let name = editGraphics.split(separator: ",").first.map(String.init) ?? ""
        return name.hasSuffix("-gl") || name.contains("-gl-")
    }

    /// Window settings apply: the next start opens a window, or the running
    /// VM has one.
    private var showsWindow: Bool { vm.isRunning ? runningWithWindow : enableGUI }

    /// qemuctl's VNC console: VNC_PORT is the display number (port 5900+N).
    private var vncDescription: String {
        guard let port = vm.string("VNC_PORT"), let n = Int(port) else { return "VNC console" }
        return "localhost:\(5900 + n)  (display :\(n))"
    }

    private var isCocoa: Bool {
        editDisplay.isEmpty || editDisplay.hasPrefix("cocoa")
    }

    /// retina=off in DISPLAY_TYPE (see QEMU's -display cocoa,retina=off).
    private var retinaOff: Bool {
        editDisplay.split(separator: ",").contains("retina=off")
    }

    private func setRetinaOff(_ off: Bool) {
        var parts = editDisplay.split(separator: ",").map(String.init)
            .filter { !$0.hasPrefix("retina=") }
        if parts.isEmpty { parts = ["cocoa"] }
        if off { parts.append("retina=off") }
        editDisplay = parts.joined(separator: ",")
        save(["--display_type", editDisplay])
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

            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    HStack(alignment: .top, spacing: 16) {
                        instanceSection
                        displaySection
                    }
                    if vm.isRunning {
                        launchSection
                        previewSection
                    }
                    HStack(alignment: .top, spacing: 16) {
                        networkSection
                        storageSection
                    }
                }
                .padding(24)
            }

            Spacer(minLength: 0)
        }
        .onAppear { initFields() }
        .onChange(of: vm.name) { _ in hasInitialized = false; initFields(); preview = nil }
        .task(id: "\(vm.name)-\(vm.isRunning)") { await previewLoop() }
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
                    Button("Poweroff (Hard)") { Task { await qemu.hardStop(vm.name) } }
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                        .frame(minWidth: 70)
                } primaryAction: {
                    Task { await qemu.stop(vm.name) }
                }
                .controlSize(.large)
                .fixedSize()
                .disabled(isBusy)
            } else {
                Button {
                    Task { await qemu.start(vm.name, gui: enableGUI) }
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
                    .fill(vm.isRunning ? Color.green.opacity(0.1) : Color.secondary.opacity(0.08))
            )
        }
    }

    // MARK: Instance

    private var instanceSection: some View {
        GroupBox("Instance") {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                GridRow { lbl("Name"); Text(vm.name) }
                GridRow { lbl("Architecture"); Text(vm.architecture) }
                GridRow {
                    lbl("Memory")
                    field($editMemory, width: 90, placeholder: "4G") {
                        save(["--memory_size", editMemory])
                    }
                }
                GridRow {
                    lbl("CPUs")
                    field($editTopology, width: 90, placeholder: "4") {
                        save(["--cpu_topology", editTopology])
                    }
                }
                GridRow {
                    lbl("CPU model")
                    field($editCPUType, width: 140, placeholder: "default") {
                        save(["--cpu_type", editCPUType])
                    }
                }
                GridRow { lbl("Firmware"); Text(vm.string("FIRMWARE_TYPE") ?? "efi") }
                if let pid = vm.pid {
                    GridRow { lbl("PID"); Text(String(pid)).monospacedDigit() }
                }
                GridRow {
                    lbl("Directory")
                    Text(vm.dir)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                }
            }
            .padding(8)
        }
    }

    // MARK: Display

    private var displaySection: some View {
        GroupBox("Display & Devices") {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                GridRow {
                    lbl("Console")
                    if vm.isRunning {
                        Text(runningWithWindow ? "QEMU window" : vncDescription)
                            .font(.system(size: 12))
                    } else {
                        Picker("", selection: $enableGUI) {
                            Text("QEMU window").tag(true)
                            Text("VNC").tag(false)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 200)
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
                        field($editDisplay, width: 200, placeholder: "cocoa") {
                            save(["--display_type", editDisplay])
                        }
                    }
                }
                GridRow {
                    lbl("Graphics")
                    field($editGraphics, width: 200, placeholder: "default") {
                        save(["--graphics_driver", editGraphics])
                    }
                }
                if showsWindow && graphicsIsGL {
                    GridRow {
                        lbl("GL device")
                        field($editGLDevice, width: 200, placeholder: "any GPU") {
                            save(["--gl_device", editGLDevice])
                        }
                    }
                }
                if showsWindow && isCocoa {
                    GridRow {
                        lbl("Retina")
                        Toggle("One guest pixel per screen pixel", isOn: Binding(
                            get: { !retinaOff },
                            set: { setRetinaOff(!$0) }))
                            .toggleStyle(.checkbox)
                            .disabled(vm.isRunning || isBusy)
                    }
                }
                GridRow {
                    lbl("Pointer")
                    Toggle("USB tablet (absolute)", isOn: Binding(
                        get: { vm.bool("USB_TABLET") },
                        set: { save([$0 ? "--usb_tablet" : "--no-usb_tablet"]) }))
                        .toggleStyle(.checkbox)
                        .disabled(vm.isRunning || isBusy)
                }
                if vm.hvdbtApplies {
                    GridRow {
                        lbl("x86 engine")
                        Toggle("HybridHypervisor (qemu-hvdbt)", isOn: Binding(
                            get: { vm.bool("HVDBT_ENGINE") },
                            set: { save([$0 ? "--hvdbt" : "--no-hvdbt"]) }))
                            .toggleStyle(.checkbox)
                            .disabled(vm.isRunning || isBusy)
                    }
                }
            }
            .padding(8)
        }
    }

    // MARK: Launch options

    private var launchSection: some View {
        GroupBox("CD-ROM") {
            HStack(spacing: 12) {
                if vm.isRunning {
                    TextField("ISO path…", text: $isoPath)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(maxWidth: 300)
                    Button("Browse…") { browseISO() }
                    Button("Attach") {
                        Task { await qemu.perform(vm.name, settle: 0) { try await QEMUCtl.attach(vm.name, iso: isoPath) } }
                    }
                    .disabled(isoPath.isEmpty || isBusy)
                    Button("Eject") {
                        Task { await qemu.perform(vm.name, settle: 0) { try await QEMUCtl.detach(vm.name) } }
                    }
                    .disabled(isBusy)
                }
                Spacer()
            }
            .padding(8)
        }
    }

    private func browseISO() {
        let p = NSOpenPanel()
        p.allowedContentTypes = ["iso", "img", "dmg", "cdr", "toast"]
            .compactMap { UTType(filenameExtension: $0) }
        p.canChooseDirectories = false
        if p.runModal() == .OK, let url = p.url { isoPath = url.path }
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
        guard vm.isRunning else { preview = nil; return }
        while !Task.isCancelled {
            if let img = await QEMUCtl.screenshot(vm.name) { preview = img }
            try? await Task.sleep(nanoseconds: 5_000_000_000)
        }
    }

    // MARK: Network & storage

    private var networkSection: some View {
        GroupBox("Network Interfaces") {
            VStack(alignment: .leading, spacing: 6) {
                if vm.networks.isEmpty {
                    Text("No network").font(.system(size: 12)).foregroundColor(.secondary)
                }
                ForEach(Array(vm.networks.enumerated()), id: \.offset) { idx, net in
                    HStack(spacing: 8) {
                        Text("net\(idx)").font(.system(size: 12, weight: .medium))
                        Text(net.mode).font(.system(size: 12))
                        Text(net.subnet ?? net.bridge ?? "")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(.secondary)
                        Spacer()
                        Text(net.mac ?? "")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(.secondary)
                            .textSelection(.enabled)
                    }
                }
                Text("Change networks with qemuctl edit --network or the qemuctl TUI")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
    }

    private var storageSection: some View {
        GroupBox("Disks & Shares") {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(vm.disks, id: \.self) { d in
                    Label(d, systemImage: "internaldrive")
                        .font(.system(size: 12))
                }
                ForEach(vm.shares, id: \.self) { s in
                    Label(s, systemImage: "folder")
                        .font(.system(size: 12))
                }
                if vm.disks.isEmpty && vm.shares.isEmpty {
                    Text("None").font(.system(size: 12)).foregroundColor(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
    }

    // MARK: Helpers

    private func lbl(_ s: String) -> some View {
        Text(s)
            .font(.system(size: 12))
            .foregroundColor(.secondary)
            .gridColumnAlignment(.trailing)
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
    @Environment(\.dismiss) private var dismiss

    private static let hostArch = Host.architecture

    @State private var name = ""
    @State private var architecture = QEMUCreateView.hostArch
    @State private var cpus = "4"
    @State private var memory = "4"
    @State private var disk = "64"
    @State private var firmware = "efi"
    @State private var networkMode = "shared"
    @State private var subnet = "192.168.105.0/24"
    @State private var bridge = "en0"
    @State private var hvdbt = true
    @State private var isCreating = false
    @State private var errorMessage: String?

    private var hvdbtApplies: Bool {
        QEMUCreateView.hostArch == "aarch64" && architecture == "x86_64"
    }

    private var isValid: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty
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
                Section("Instance") {
                    TextField("Name", text: $name, prompt: Text("Folder/Name, e.g. Linux/Debian"))
                    Picker("Architecture", selection: $architecture) {
                        Text("x86_64").tag("x86_64")
                        Text("aarch64").tag("aarch64")
                        Text("ppc (PowerMac)").tag("ppc")
                        Text("m68k (Quadra)").tag("m68k")
                    }
                    TextField("CPUs", text: $cpus)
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
                    if hvdbtApplies {
                        Toggle("HybridHypervisor x86 engine", isOn: $hvdbt)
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
        .frame(width: 440, height: 560)
    }

    private func create() {
        errorMessage = nil
        isCreating = true
        let vmName = name.trimmingCharacters(in: .whitespaces)
        var flags = ["--cpu_architecture", architecture,
                     "--cpu_topology", cpus,
                     "--memory_size", "\(memory)G",
                     "--disk", "name=root,size=\(disk)G"]
        if architecture == "x86_64" { flags += ["--firmware_type", firmware] }
        if hvdbtApplies { flags.append(hvdbt ? "--hvdbt" : "--no-hvdbt") }
        switch networkMode {
        case "shared":
            let net = subnet.isEmpty ? "192.168.105.0/24" : subnet
            flags += ["--network", "mode=shared,subnet=\(net)"]
        case "bridged":
            flags += ["--network", "mode=bridged,bridge=\(bridge)"]
        default:
            break  // no --network: the VM has none
        }
        Task {
            do {
                try await QEMUCtl.create(vmName, flags)
                await qemu.refresh()
                selection = QEMUVM.tag(for: vmName)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                isCreating = false
            }
        }
    }
}
