import SwiftUI
import AppKit

// MARK: - Create

/// The create sheet's Docker host form. There's only ever one Docker host,
/// so the name defaults to "Docker".
struct CreateDockerView: View {
    @ObservedObject var manager: VMManager
    var onBack: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    private static let hostCPUs = ProcessInfo.processInfo.activeProcessorCount
    private static let hostMemoryGB = Int(ProcessInfo.processInfo.physicalMemory / 1_073_741_824)

    @State private var name = "Docker"
    @State private var folder = ""
    @State private var cpus = String(min(4, hostCPUs))
    @State private var memoryGB = String(min(4, max(1, hostMemoryGB / 2)))
    @State private var diskGB = "64"
    @State private var shareHome = true
    @State private var progress: DockerProgress?
    @State private var creation: Task<Void, Never>?
    /// Asked once: it looks at files
    @State private var needsDownload = CoreOSImage.needsDownload
    @State private var errorMessage: String?

    private var isValid: Bool {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, !n.contains("/"), !n.hasPrefix("."),
              let c = Int(cpus), let m = Int(memoryGB), let d = Int(diskGB) else { return false }
        return (1...Self.hostCPUs).contains(c) && (1...Self.hostMemoryGB).contains(m) && d >= 8
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Create Docker Host")
                    .font(.title3.weight(.semibold))
                Spacer()
            }
            .padding()

            Divider()

            Form {
                Section {
                    LabeledContent("Name") {
                        TextField("", text: $name).textFieldStyle(.roundedBorder)
                    }
                    LabeledContent("Folder") {
                        FolderPicker(folders: manager.folders, selection: $folder)
                    }
                }
                Section {
                    numberRow("CPUs", $cpus, unit: "of \(Self.hostCPUs)")
                    numberRow("Memory", $memoryGB, unit: "GB of \(Self.hostMemoryGB)")
                    numberRow("Docker data", $diskGB, unit: "GB")
                } footer: {
                    Text("Docker data is the disk for images, containers and volumes (/var/lib/docker). It only takes up the space it uses, and it can be made bigger later.")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
                Section {
                    Toggle("Share my home folder", isOn: $shareHome)
                } footer: {
                    Text("Mounted at \(NSHomeDirectory()) in the VM too, so docker run -v with paths on this Mac works.")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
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
            .disabled(progress != nil)

            Divider()

            // Outside of the form, where it can't be scrolled away
            if let progress {
                DockerProgressView(progress: progress)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding([.horizontal, .top])
            } else {
                Label(systemNote, systemImage: needsDownload ? "arrow.down.circle" : "info.circle")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding([.horizontal, .top])
            }

            HStack {
                if let onBack { Button("Back", action: onBack).disabled(progress != nil) }
                Button("Cancel") {
                    // A download stops, and continues there the next time
                    creation?.cancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Create") { create() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isValid || progress != nil)
            }
            .padding()
        }
        .frame(width: 440, height: 550)
    }

    private var systemNote: String {
        let start = needsDownload
            ? "This downloads Fedora CoreOS, the system that runs Docker (\(CoreOSImage.downloadSize))."
            : "Docker runs on Fedora CoreOS."
        return start + " It keeps itself up to date afterwards."
    }

    private func numberRow(_ label: String, _ value: Binding<String>, unit: String) -> some View {
        LabeledContent(label) {
            HStack(spacing: 6) {
                TextField("", text: value)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 70)
                    .onChange(of: value.wrappedValue) { v in
                        let digits = v.filter(\.isNumber)
                        if digits != v { value.wrappedValue = digits }
                    }
                Text(unit).foregroundColor(.secondary).font(.system(size: 12))
            }
        }
    }

    private func create() {
        errorMessage = nil
        progress = DockerProgress("Starting…")
        let (n, f, c, m, d, share) = (name.trimmingCharacters(in: .whitespaces), folder,
                                      Int(cpus) ?? 4, memoryGB + "G", diskGB + "G", shareHome)
        creation = Task.detached {
            do {
                try VMCtl().createDocker(name: n, cpus: c, memory: m, disk: d, folder: f,
                                         shareHome: share) { step in
                    Task { @MainActor in progress = step }
                }
                await MainActor.run {
                    Task {
                        await manager.refresh()
                        manager.selectedVM = n
                    }
                    dismiss()
                }
            } catch {
                await MainActor.run {
                    progress = nil
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}

// MARK: - Detail

/// A Docker host's settings in its detail view: how to reach it, the data
/// disk (grow only) and the home folder share.
struct DockerSettingsSection: View {
    let vm: VMEntry
    @ObservedObject var manager: VMManager

    @State private var settings: DockerSettings?
    @State private var currentBytes: UInt64 = 0
    @State private var diskGB = ""
    @State private var idle = ""
    @State private var copied = false

    private var socketPath: String {
        VMCtl.dockerSocket(vmDir: URL(fileURLWithPath: vm.dir)).path
    }

    private var currentGB: Int { Int((currentBytes + 1_073_741_823) / 1_073_741_824) }

    var body: some View {
        GroupBox("Docker") {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                GridRow {
                    lbl("Socket")
                    VStack(alignment: .leading, spacing: 4) {
                        Text(socketPath)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                        Button(copied ? "Copied" : "Copy DOCKER_HOST") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(
                                "export DOCKER_HOST=unix://\(socketPath)", forType: .string)
                            copied = true
                        }
                        .controlSize(.small)
                    }
                }
                GridRow {
                    lbl("Data")
                    if vm.isRunning {
                        Text(VMCtl.formatSize(currentBytes))
                    } else {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                TextField("", text: $diskGB)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 70)
                                    .onChange(of: diskGB) { v in
                                        let d = v.filter(\.isNumber)
                                        if d != v { diskGB = d }
                                    }
                                Text("GB").foregroundColor(.secondary)
                                Button("Grow") { grow() }
                                    .disabled((Int(diskGB) ?? 0) <= currentGB)
                            }
                            Text("/var/lib/docker. It can only grow; the VM grows its file system at the next start.")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                GridRow {
                    lbl("Home")
                    Toggle(isOn: Binding(
                        get: { settings?.share_home ?? true },
                        set: { setShareHome($0) })) {
                        Text("Share \(NSHomeDirectory()) at the same path")
                    }
                    .toggleStyle(.checkbox)
                    .disabled(vm.isRunning)
                }
                GridRow {
                    lbl("Idle stop")
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            TextField("", text: $idle)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 50)
                                .disabled(vm.isRunning)
                                .onChange(of: idle) { v in
                                    let d = v.filter(\.isNumber)
                                    if d != v { idle = d }
                                }
                                .onSubmit { setIdle() }
                            Text("minutes").foregroundColor(.secondary)
                            if !vm.isRunning, let m = Int(idle), m != settings?.idleMinutes {
                                Button("Set") { setIdle() }.controlSize(.small)
                            }
                        }
                        Text("Started by a docker command, it stops after this long with no docker use and no running containers. 0: never.")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                GridRow {
                    lbl("System")
                    if let progress = manager.dockerProgress {
                        DockerProgressView(progress: progress)
                    } else {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Fedora CoreOS")
                            Text("Updates itself now and then, for the next start.")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                if vm.isRunning {
                    GridRow {
                        Color.clear.frame(width: 1, height: 1)
                        Text("Stop the VM to change these")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: vm.name + vm.status) { load() }
    }

    private func load() {
        copied = false
        let ctl = VMCtl()
        settings = (try? ctl.loadConfig(URL(fileURLWithPath: vm.dir).appendingPathComponent("vm.yaml")))?.docker
        currentBytes = (try? ctl.dockerDataSize(name: vm.name)) ?? 0
        diskGB = String(currentGB)
        idle = String(settings?.idleMinutes ?? DockerSettings.defaultIdleMinutes)
    }

    private func setIdle() {
        guard let m = Int(idle) else { return }
        do {
            try VMCtl().updateDocker(name: vm.name, idleMinutes: m)
            load()
        } catch {
            manager.lastError = error.localizedDescription
        }
    }

    private func grow() {
        do {
            try VMCtl().updateDocker(name: vm.name, dataSize: diskGB + "G")
            load()
        } catch {
            manager.lastError = error.localizedDescription
        }
    }

    private func setShareHome(_ on: Bool) {
        do {
            try VMCtl().updateDocker(name: vm.name, shareHome: on)
            load()
        } catch {
            manager.lastError = error.localizedDescription
        }
    }

    private func lbl(_ t: String) -> some View {
        Text(t)
            .font(.system(size: 12, weight: .medium))
            .foregroundColor(.secondary)
            .frame(width: 70, alignment: .trailing)
    }
}

/// A bar while something is downloaded, else a wheel
private struct DockerProgressView: View {
    let progress: DockerProgress

    var body: some View {
        if let fraction = progress.fraction {
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: fraction)
                Text(progress.text)
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundColor(.secondary)
            }
        } else {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(progress.text).font(.system(size: 12))
            }
        }
    }
}
