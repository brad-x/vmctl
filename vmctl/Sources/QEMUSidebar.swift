import SwiftUI

/// A folder under qemuctl's base path, with the folders and VMs in it.
struct QEMUFolderNode: Identifiable {
    let id: String          // path, e.g. "Classic/Mac"
    var name: String { String(id.split(separator: "/").last ?? Substring(id)) }
    var folders: [QEMUFolderNode]
    var vms: [QEMUVM]

    /// The tree for one level: folders and VMs directly under `prefix`
    /// ("" = the top level).
    static func level(_ prefix: String, folders: [String], vms: [QEMUVM])
        -> (folders: [QEMUFolderNode], vms: [QEMUVM]) {
        // Folders named in VM paths count too (qemuctl's list only knows VMs)
        var all = Set(folders)
        for vm in vms {
            var parts = vm.name.split(separator: "/").dropLast().map(String.init)
            while !parts.isEmpty {
                all.insert(parts.joined(separator: "/"))
                parts.removeLast()
            }
        }
        func parent(_ path: String) -> String {
            let parts = path.split(separator: "/")
            return parts.dropLast().joined(separator: "/")
        }
        let childFolders = all.filter { parent($0) == prefix }.sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
        let nodes = childFolders.map { path -> QEMUFolderNode in
            let sub = level(path, folders: folders, vms: vms)
            return QEMUFolderNode(id: path, folders: sub.folders, vms: sub.vms)
        }
        let leaves = vms.filter { parent($0.name) == prefix }
            .sorted { $0.leafName.localizedStandardCompare($1.leafName) == .orderedAscending }
        return (nodes, leaves)
    }
}

/// A folder-name prompt: a new folder in `parent`, or renaming `path`.
private enum FolderPrompt: Identifiable {
    case new(parent: String)
    case rename(path: String)

    var id: String {
        switch self {
        case .new(let p): return "new:" + p
        case .rename(let p): return "rename:" + p
        }
    }
}

/// The QEMU part of the sidebar, following qemuctl's folders.
struct QEMUSidebarSection: View {
    @ObservedObject var qemu: QEMUManager
    @State private var collapsed: Set<String> = []
    @State private var prompt: FolderPrompt?
    @State private var promptText = ""

    var body: some View {
        let top = QEMUFolderNode.level("", folders: qemu.folders, vms: qemu.vms)
        Section {
            ForEach(top.folders) { node in
                QEMUFolderRow(node: node, qemu: qemu, collapsed: $collapsed,
                              newFolder: { askNew(in: $0) }, rename: { askRename($0) })
            }
            ForEach(top.vms) { vm in
                QEMUSidebarRow(vm: vm, qemu: qemu)
            }
        } header: {
            HStack {
                Text("QEMU")
                Spacer()
            }
            .contentShape(Rectangle())
            .contextMenu {
                Button("New Folder…") { askNew(in: "") }
            }
            // Drop here to move to the top level
            .dropDestination(for: String.self) { items, _ in
                Task { for item in items { await qemu.move(item, into: "") } }
                return true
            }
        }
        .alert(promptTitle, isPresented: Binding(
            get: { prompt != nil }, set: { if !$0 { prompt = nil } })) {
            TextField("Name", text: $promptText)
            Button("Cancel", role: .cancel) { prompt = nil }
            Button("OK") { commitPrompt() }
        }
    }

    private var promptTitle: String {
        switch prompt {
        case .new(let parent)?: return parent.isEmpty ? "New Folder" : "New Folder in \(parent)"
        case .rename(let path)?: return "Rename \(path)"
        case nil: return ""
        }
    }

    private func askNew(in parent: String) {
        promptText = ""
        prompt = .new(parent: parent)
    }

    private func askRename(_ path: String) {
        promptText = String(path.split(separator: "/").last ?? "")
        prompt = .rename(path: path)
    }

    private func commitPrompt() {
        let name = promptText.trimmingCharacters(in: .whitespaces)
        guard let current = prompt, !name.isEmpty, !name.contains("/") else {
            prompt = nil
            return
        }
        prompt = nil
        switch current {
        case .new(let parent):
            let path = parent.isEmpty ? name : parent + "/" + name
            Task { await qemu.perform(path, settle: 0) { try await QEMUCtl.makeFolder(path) } }
        case .rename(let path):
            let parent = path.split(separator: "/").dropLast().joined(separator: "/")
            let target = parent.isEmpty ? name : parent + "/" + name
            if qemu.vms.contains(where: { $0.name.hasPrefix(path + "/") && $0.isRunning }) {
                qemu.lastError = "\(path) has running VMs: stop them before renaming it"
                return
            }
            Task {
                var moved = false
                await qemu.perform(path, settle: 0) {
                    try await QEMUCtl.moveFolder(path, to: target)
                    moved = true
                }
                if moved { qemu.onMoved?(path, target) }
            }
        }
    }
}

/// A folder row with a disclosure triangle; VMs and folders can be dropped
/// on it.
struct QEMUFolderRow: View {
    let node: QEMUFolderNode
    @ObservedObject var qemu: QEMUManager
    @Binding var collapsed: Set<String>
    let newFolder: (String) -> Void
    let rename: (String) -> Void

    private var isEmpty: Bool { node.folders.isEmpty && node.vms.isEmpty }

    var body: some View {
        DisclosureGroup(isExpanded: Binding(
            get: { !collapsed.contains(node.id) },
            set: { if $0 { collapsed.remove(node.id) } else { collapsed.insert(node.id) } })) {
            ForEach(node.folders) { child in
                QEMUFolderRow(node: child, qemu: qemu, collapsed: $collapsed,
                              newFolder: newFolder, rename: rename)
            }
            ForEach(node.vms) { vm in
                QEMUSidebarRow(vm: vm, qemu: qemu)
            }
        } label: {
            Label(node.name, systemImage: "folder")
                .font(.system(size: 13))
                .draggable(QEMUManager.folderPrefix + node.id)
                .dropDestination(for: String.self) { items, _ in
                    Task { for item in items { await qemu.move(item, into: node.id) } }
                    return true
                }
                .contextMenu {
                    Button("New Folder…") { newFolder(node.id) }
                    Button("Rename…") { rename(node.id) }
                    Divider()
                    Button("Delete", role: .destructive) {
                        Task { await qemu.perform(node.id, settle: 0) { try await QEMUCtl.removeFolder(node.id) } }
                    }
                    .disabled(!isEmpty)
                }
        }
    }
}
