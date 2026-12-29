import SwiftUI
import AppKit

/// The sidebar's +: pick the kind of VM, then fill in that kind's form.
struct NewVMSheet: View {
    @ObservedObject var manager: VMManager
    @ObservedObject var qemu: QEMUManager
    @Environment(\.dismiss) private var dismiss

    enum Kind { case vz, qemu, docker }

    @State private var kind: Kind = .vz
    @State private var chosen = false

    var body: some View {
        if chosen {
            switch kind {
            case .vz:
                CreateVMView(manager: manager, onBack: { chosen = false })
            case .qemu:
                QEMUCreateView(qemu: qemu, selection: $manager.selectedVM,
                               folders: manager.folders, onBack: { chosen = false })
            case .docker:
                CreateDockerView(manager: manager, onBack: { chosen = false })
            }
        } else {
            chooser
        }
    }

    private var chooser: some View {
        VStack(spacing: 0) {
            HStack {
                Text("New Virtual Machine")
                    .font(.title3.weight(.semibold))
                Spacer()
            }
            .padding()

            Divider()

            HStack(spacing: 12) {
                card(.vz, icon: "apple.logo", title: "Apple Virtualization",
                     detail: "Virtualization.framework. Linux guests for this Mac's own architecture, at native speed.")
                card(.qemu, icon: "cpu", title: "QEMU",
                     detail: qemu.available
                        ? "Any architecture: x86_64, aarch64, PowerPC, m68k. Hypervisor.framework, the HybridHypervisor engine or emulation."
                        : "QEMU isn't installed.")
                    .disabled(!qemu.available)
                card(.docker, icon: "shippingbox", title: "Docker Host",
                     detail: existingDocker.map { "You already have one: \($0). vmctl runs a single Docker host." }
                        ?? "Docker Engine in a Fedora CoreOS VM that updates itself. docker commands on this Mac use it.")
                    .disabled(existingDocker != nil)
            }
            .padding()
            .frame(maxHeight: .infinity)

            Divider()

            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Continue") { chosen = true }
                    .keyboardShortcut(.defaultAction)
                    .disabled(kind == .docker && existingDocker != nil)
            }
            .padding()
        }
        .frame(width: 660, height: 300)
    }

    /// The Docker host, if there is one: there can only be one.
    private var existingDocker: String? { manager.vms.first(where: \.isDocker)?.name }

    private func card(_ k: Kind, icon: String, title: String, detail: String) -> some View {
        let selected = kind == k
        let unavailable = (k == .qemu && !qemu.available) || (k == .docker && existingDocker != nil)
        return VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 32))
                .foregroundColor(selected ? .accentColor : .secondary)
                .frame(height: 40)
            Text(title)
                .font(.headline)
            Text(detail)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 8)
            .fill(selected ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 8)
            .stroke(selected ? Color.accentColor : Color.secondary.opacity(0.25), lineWidth: selected ? 2 : 1))
        .opacity(unavailable ? 0.45 : 1)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { kind = k; chosen = true }
        .onTapGesture { kind = k }
    }
}

/// Where a new VM goes: the top of ~/.vmctl or one of its folders, from a
/// pop-up or a folder panel that stays inside ~/.vmctl.
struct FolderPicker: View {
    let folders: [String]
    @Binding var selection: String   // "" = the top level

    /// A folder made in the panel shows up before the next refresh
    private var options: [String] {
        selection.isEmpty || folders.contains(selection) ? folders : (folders + [selection]).sorted()
    }

    var body: some View {
        HStack {
            Picker("", selection: $selection) {
                Text((VMCtl.vmctlHome.path as NSString).abbreviatingWithTildeInPath + " (top level)").tag("")
                if !options.isEmpty { Divider() }
                ForEach(options, id: \.self) { Text($0).tag($0) }
            }
            .labelsHidden()
            Button("Choose…") { choose() }
        }
    }

    private func choose() {
        let home = VMCtl.vmctlHome
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose a folder in \(home.path) for the new VM"
        panel.directoryURL = selection.isEmpty ? home : home.appendingPathComponent(selection)
        let delegate = FolderPanelDelegate()
        panel.delegate = delegate
        if panel.runModal() == .OK, let url = panel.url, let rel = FolderPanelDelegate.folder(url) {
            selection = rel
        }
        withExtendedLifetime(delegate) {}
    }
}

/// Keeps the folder panel to ~/.vmctl's folders: no VM directories and
/// nothing outside it.
private final class FolderPanelDelegate: NSObject, NSOpenSavePanelDelegate {
    /// The folder path under ~/.vmctl ("" for itself), nil for anything else.
    static func folder(_ url: URL) -> String? {
        let base = VMCtl.vmctlHome.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let comps = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        guard comps.count >= base.count, Array(comps.prefix(base.count)) == base else { return nil }
        let rel = comps.dropFirst(base.count)
        guard !rel.contains(where: { $0.hasPrefix(".") }) else { return nil }
        // Inside or at a VM directory, of either kind
        let fm = FileManager.default
        var dir = URL(fileURLWithPath: "/" + base.dropFirst().joined(separator: "/"), isDirectory: true)
        for name in rel {
            dir.appendPathComponent(name)
            if fm.fileExists(atPath: dir.appendingPathComponent("vm.yaml").path)
                || fm.fileExists(atPath: dir.appendingPathComponent("vm.yml").path)
                || fm.fileExists(atPath: dir.appendingPathComponent(name + ".yml").path) {
                return nil
            }
        }
        return rel.joined(separator: "/")
    }

    func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
        Self.folder(url) != nil
    }

    func panel(_ sender: Any, validate url: URL) throws {
        guard Self.folder(url) != nil else {
            throw VMCtlError.configError("Choose \(VMCtl.vmctlHome.path) or a folder in it (not a VM)")
        }
    }
}
