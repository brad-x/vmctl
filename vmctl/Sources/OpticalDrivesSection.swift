import SwiftUI
import UniformTypeIdentifiers

/// What the optical drives section does to a VM: qemuctl for QEMU, VMCtl for
/// Virtualization. Each change is saved, and made at once if the VM runs.
struct OpticalDriveActions {
    let insert: (_ drive: Int, _ path: String) async throws -> Void
    let eject: (_ drive: Int) async throws -> Void
    let add: () async throws -> Void
    let remove: (_ drive: Int) async throws -> Void
    /// nil: boot from the disk
    let boot: (_ drive: Int?) async throws -> Void
}

/// A VM's optical drives, the same for QEMU and Virtualization VMs.
struct OpticalDrivesSection: View {
    let drives: [OpticalDrive]
    let bootSupported: Bool
    let isRunning: Bool
    let isBusy: Bool
    let actions: OpticalDriveActions
    /// Runs an action, showing progress and errors
    let perform: (@escaping () async throws -> Void) -> Void

    var body: some View {
        GroupBox("CD/DVD Drives") {
            VStack(alignment: .leading, spacing: 8) {
                if drives.isEmpty {
                    Text("No drives").font(.system(size: 12)).foregroundColor(.secondary)
                }
                ForEach(drives) { d in
                    row(d)
                    if d.drive < drives.count - 1 { Divider() }
                }
                HStack {
                    Button {
                        perform(actions.add)
                    } label: { Label("Add Drive", systemImage: "plus.circle") }
                        .disabled(isBusy || drives.count >= VMConfig.maxOpticalDrives)
                    Spacer()
                    Text(note)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
    }

    private var note: String {
        if isRunning { return "Discs change at once; the boot disc counts from the next start" }
        guard bootSupported, let d = drives.first(where: { $0.boot }), d.path != nil, !d.missing else { return "" }
        return "Starts from the disc until you turn Boot off"
    }

    private func row(_ d: OpticalDrive) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: d.path == nil ? "opticaldiscdrive" : "opticaldisc.fill")
                    .foregroundColor(.secondary)
                    .frame(width: 18)
                Text(d.path.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "Empty")
                    .font(.system(size: 12))
                    .foregroundColor(d.path == nil ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(d.path ?? "No disc in this drive")
                Spacer(minLength: 4)
                if !isRunning {
                    Button { perform { try await actions.remove(d.drive) } } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.plain)
                    .help("Remove this drive")
                    .disabled(isBusy)
                }
            }
            if d.missing {
                Label("File not found: the drive starts empty", systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundColor(.orange)
                    .padding(.leading, 26)
            }
            HStack(spacing: 8) {
                Button(d.path == nil ? "Insert…" : "Change…") { choose(for: d) }
                Button("Eject") { perform { try await actions.eject(d.drive) } }
                    .disabled(d.path == nil)
                Spacer(minLength: 4)
                if bootSupported {
                    Toggle("Boot from this disc", isOn: Binding(
                        get: { d.boot },
                        set: { on in perform { try await actions.boot(on ? d.drive : nil) } }))
                        .toggleStyle(.checkbox)
                        .font(.system(size: 12))
                        .disabled(d.path == nil)
                        .help("Try this disc before the disks at every start")
                }
            }
            .controlSize(.small)
            .disabled(isBusy)
            .padding(.leading, 26)
        }
    }

    private func choose(for d: OpticalDrive) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["iso", "img", "dmg", "cdr", "toast"]
            .compactMap { UTType(filenameExtension: $0) }
        panel.canChooseDirectories = false
        panel.message = "Choose a disc image"
        if let path = d.path {
            panel.directoryURL = URL(fileURLWithPath: path).deletingLastPathComponent()
        }
        if panel.runModal() == .OK, let url = panel.url {
            perform { try await actions.insert(d.drive, url.path) }
        }
    }
}
