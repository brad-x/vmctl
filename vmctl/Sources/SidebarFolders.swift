import SwiftUI

/// A VM as the sidebar's folder trees see it. Both kinds live in the same
/// folders under ~/.vmctl; each sidebar section shows its own kind.
protocol FolderedVM: Identifiable {
    /// The folder it's in ("Classic/Mac"), nil at the top level.
    var folder: String? { get }
    var sortName: String { get }
    var isRunning: Bool { get }
}

extension QEMUVM: FolderedVM { var sortName: String { leafName } }
extension VMEntry: FolderedVM { var sortName: String { name } }

/// A folder under ~/.vmctl, with the folders and VMs (of one kind) in it.
struct FolderNode<VM: FolderedVM>: Identifiable {
    let path: String        // e.g. "Classic/Mac"
    /// Both sections show the same folders in one List: their rows need
    /// different ids, or the outline mixes them up.
    let scope: String
    var id: String { scope + ":" + path }
    var name: String { String(path.split(separator: "/").last ?? Substring(path)) }
    var folders: [FolderNode<VM>]
    var vms: [VM]

    /// The tree for one level: folders and VMs directly under `prefix`
    /// ("" = the top level).
    static func level(_ prefix: String, scope: String, folders: [String], vms: [VM])
        -> (folders: [FolderNode<VM>], vms: [VM]) {
        // Folders that VMs are in count even if the listing missed them
        var all = Set(folders)
        for vm in vms {
            var parts = (vm.folder ?? "").split(separator: "/").map(String.init)
            while !parts.isEmpty {
                all.insert(parts.joined(separator: "/"))
                parts.removeLast()
            }
        }
        func parent(_ path: String) -> String {
            path.split(separator: "/").dropLast().joined(separator: "/")
        }
        let childFolders = all.filter { parent($0) == prefix }.sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
        let nodes = childFolders.map { path -> FolderNode<VM> in
            let sub = level(path, scope: scope, folders: folders, vms: vms)
            return FolderNode(path: path, scope: scope, folders: sub.folders, vms: sub.vms)
        }
        let leaves = vms.filter { ($0.folder ?? "") == prefix }
            .sorted { $0.sortName.localizedStandardCompare($1.sortName) == .orderedAscending }
        return (nodes, leaves)
    }

    /// The folders a section shows: those holding its own VMs, and empty
    /// ones; not those holding only the other kind's VMs.
    static func shown(_ all: [String], mine: [String?], others: [String?]) -> [String] {
        func holds(_ f: String, _ folders: [String?]) -> Bool {
            folders.contains { $0.map { $0 == f || $0.hasPrefix(f + "/") } ?? false }
        }
        return all.filter { holds($0, mine) || !holds($0, others) }
    }
}

/// Folder and move actions for both sections. Folder changes go through
/// qemuctl when it's installed (it renames its VMs along with their folders);
/// VMCtlKit does them otherwise.
@MainActor
struct VMLibrary {
    let manager: VMManager
    let qemu: QEMUManager

    /// Drag payload prefixes (QEMU VMs are dragged by name)
    static let folderPrefix = "folder:"
    static let vzPrefix = "vz:"

    /// Folders with anything in them: subfolders or VMs of either kind.
    var occupied: Set<String> {
        var set = Set<String>()
        func addAncestors(_ path: String?, includingSelf: Bool) {
            var parts = (path ?? "").split(separator: "/").map(String.init)
            if !includingSelf { parts.removeLast() }
            while !parts.isEmpty {
                set.insert(parts.joined(separator: "/"))
                parts.removeLast()
            }
        }
        for vm in manager.vms { addAncestors(vm.folder, includingSelf: true) }
        for vm in qemu.vms { addAncestors(vm.folder, includingSelf: true) }
        for f in manager.folders where f.contains("/") { addAncestors(f, includingSelf: false) }
        return set
    }

    private func runs(in folder: String) -> Bool {
        func inside(_ f: String?) -> Bool { f.map { $0 == folder || $0.hasPrefix(folder + "/") } ?? false }
        return manager.vms.contains { $0.isRunning && inside($0.folder) }
            || qemu.vms.contains { $0.isRunning && inside($0.folder) }
    }

    @discardableResult
    private func folderChange(_ label: String, qemuctl: @escaping () async throws -> Void,
                              native: () throws -> Void) async -> Bool {
        var done = false
        if qemu.available {
            await qemu.perform(label, settle: 0) {
                try await qemuctl()
                done = true
            }
        } else {
            do {
                try native()
                done = true
            } catch {
                manager.lastError = error.localizedDescription
            }
        }
        await manager.refresh()
        return done
    }

    func makeFolder(_ path: String) async {
        await folderChange(path, qemuctl: { try await QEMUCtl.makeFolder(path) },
                           native: { try VMCtl.makeFolder(path) })
    }

    func removeFolder(_ path: String) async {
        await folderChange(path, qemuctl: { try await QEMUCtl.removeFolder(path) },
                           native: { try VMCtl.removeFolder(path) })
    }

    /// Move or rename a folder; refused while any VM in it runs.
    func moveFolder(_ path: String, to target: String) async {
        if runs(in: path) {
            manager.lastError = "\(path) has running VMs: stop them before moving it"
            return
        }
        if await folderChange(path, qemuctl: { try await QEMUCtl.moveFolder(path, to: target) },
                              native: { try VMCtl.moveFolder(path, to: target) }) {
            qemu.onMoved?(path, target)
        }
    }

    /// Move a dragged VM or folder into `folder` ("" = the top level).
    func move(_ item: String, into folder: String) async {
        if item.hasPrefix(Self.vzPrefix) {
            let name = String(item.dropFirst(Self.vzPrefix.count))
            do {
                try VMCtl().move(name: name, toFolder: folder)
            } catch {
                manager.lastError = error.localizedDescription
            }
            await manager.refresh()
            return
        }
        let isFolder = item.hasPrefix(Self.folderPrefix)
        let path = isFolder ? String(item.dropFirst(Self.folderPrefix.count)) : item
        let leaf = path.split(separator: "/").last.map(String.init) ?? path
        let target = folder.isEmpty ? leaf : folder + "/" + leaf
        guard target != path, !(folder + "/").hasPrefix(path + "/") else { return }
        if isFolder {
            await moveFolder(path, to: target)
            return
        }
        if qemu.vms.first(where: { $0.name == path })?.isRunning == true {
            qemu.lastError = "\(path) is running: stop it before moving it"
            return
        }
        var moved = false
        await qemu.perform(path, settle: 0) {
            try await QEMUCtl.moveVM(path, to: target)
            moved = true
        }
        await manager.refresh()
        if moved { qemu.onMoved?(path, target) }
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

/// One sidebar section (Virtualization or QEMU): its VMs in their folders.
struct FolderedSection<VM: FolderedVM, Row: View>: View {
    let title: String
    let vms: [VM]
    /// Folders to show (see FolderNode.shown)
    let folders: [String]
    let library: VMLibrary
    @ViewBuilder let row: (VM) -> Row

    @State private var collapsed: Set<String> = []
    @State private var prompt: FolderPrompt?
    @State private var promptText = ""

    var body: some View {
        let top = FolderNode.level("", scope: title, folders: folders, vms: vms)
        let occupied = library.occupied
        Section {
            ForEach(top.folders) { node in
                FolderRow(node: node, library: library, occupied: occupied,
                          collapsed: $collapsed, row: row,
                          newFolder: { askNew(in: $0) }, rename: { askRename($0) })
            }
            ForEach(top.vms) { vm in
                row(vm)
            }
        } header: {
            HStack {
                Text(title)
                Spacer()
            }
            .contentShape(Rectangle())
            .contextMenu {
                Button("New Folder…") { askNew(in: "") }
            }
            // Drop here to move to the top level
            .dropDestination(for: String.self) { items, _ in
                Task { for item in items { await library.move(item, into: "") } }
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
        guard let current = prompt, !name.isEmpty, !name.contains("/"), !name.hasPrefix(".") else {
            prompt = nil
            return
        }
        prompt = nil
        switch current {
        case .new(let parent):
            let path = parent.isEmpty ? name : parent + "/" + name
            Task { await library.makeFolder(path) }
        case .rename(let path):
            let parent = path.split(separator: "/").dropLast().joined(separator: "/")
            let target = parent.isEmpty ? name : parent + "/" + name
            Task { await library.moveFolder(path, to: target) }
        }
    }
}

/// A folder row with a disclosure triangle; VMs and folders can be dropped
/// on it.
struct FolderRow<VM: FolderedVM, Row: View>: View {
    let node: FolderNode<VM>
    let library: VMLibrary
    let occupied: Set<String>
    @Binding var collapsed: Set<String>
    let row: (VM) -> Row
    let newFolder: (String) -> Void
    let rename: (String) -> Void

    var body: some View {
        DisclosureGroup(isExpanded: Binding(
            get: { !collapsed.contains(node.path) },
            set: { if $0 { collapsed.remove(node.path) } else { collapsed.insert(node.path) } })) {
            ForEach(node.folders) { child in
                FolderRow(node: child, library: library, occupied: occupied,
                          collapsed: $collapsed, row: row,
                          newFolder: newFolder, rename: rename)
            }
            ForEach(node.vms) { vm in
                row(vm)
            }
        } label: {
            Label(node.name, systemImage: "folder")
                .font(.system(size: 13))
                .draggable(VMLibrary.folderPrefix + node.path)
                .dropDestination(for: String.self) { items, _ in
                    Task { for item in items { await library.move(item, into: node.path) } }
                    return true
                }
                .contextMenu {
                    Button("New Folder…") { newFolder(node.path) }
                    Button("Rename…") { rename(node.path) }
                    Divider()
                    Button("Delete", role: .destructive) {
                        Task { await library.removeFolder(node.path) }
                    }
                    .disabled(occupied.contains(node.path))
                }
        }
    }
}
