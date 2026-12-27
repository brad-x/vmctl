import Foundation

// Folders below ~/.vmctl, and moving things between them. A folder or VM is
// called by its path from there: "Linux/Old".

extension VMCtl {
    public static func makeFolder(_ path: String) throws {
        try checkPath(path)
        let url = vmctlHome.appendingPathComponent(path)
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw VMCtlError.configError("\(path) already exists")
        }
        if let vm = outerVM(of: path) { throw VMCtlError.configError("\(vm) is a VM, not a folder") }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    public static func removeFolder(_ path: String) throws {
        try checkIsFolder(path)
        let url = vmctlHome.appendingPathComponent(path)
        let left = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
        guard left.allSatisfy({ $0 == ".DS_Store" }) else {
            throw VMCtlError.configError("\(path) is not empty")
        }
        try FileManager.default.removeItem(at: url)
    }

    /// Move or rename a folder with everything in it, while no VM in it runs.
    public static func moveFolder(_ path: String, to new: String) throws {
        try checkIsFolder(path)
        try checkPath(new)
        guard !(new + "/").hasPrefix(path + "/") else {
            throw VMCtlError.configError("cannot move \(path) into itself")
        }
        if let vm = outerVM(of: new) { throw VMCtlError.configError("\(vm) is a VM, not a folder") }
        let running = runningVMNames(in: path)
        guard running.isEmpty else {
            throw VMCtlError.configError("\(path) has running VMs: stop \(running.joined(separator: ", ")) first")
        }
        try moveDirectory(path, to: new)
    }

    private static func runningVMNames(in folder: String) -> [String] {
        let ctl = VMCtl()
        let start = vmctlHome.appendingPathComponent(folder).path + "/"
        let running = scan().vms.filter { $0.path.hasPrefix(start) && ctl.isRunning(dir: $0) }
        return running.map(\.lastPathComponent)
            + ctl.qemuVMs().filter { $0.name.hasPrefix(folder + "/") && $0.state != .stopped }.map(\.name)
    }

    // MARK: Checks

    /// Refuses a path that can't be a VM's or a folder's.
    static func checkPath(_ path: String) throws {
        func invalid(_ reason: String) -> VMCtlError { .configError("\"\(path)\": \(reason)") }

        for name in path.components(separatedBy: "/") {
            guard !name.isEmpty else {
                throw invalid("a name is missing, before or after a slash")
            }
            guard !name.hasPrefix(".") else { throw invalid("a name can't start with a dot") }
            guard !name.hasPrefix(" "), !name.hasSuffix(" ") else {
                throw invalid("a name can't start or end with a space")
            }
            let forbidden = CharacterSet.controlCharacters
                .union(.whitespacesAndNewlines).subtracting(CharacterSet(charactersIn: " "))
            guard name.rangeOfCharacter(from: forbidden) == nil else {
                throw invalid("a name can't have tabs, line breaks or control characters")
            }
        }
    }

    private static func checkIsFolder(_ path: String) throws {
        guard scan().folders.contains(path) else {
            throw VMCtlError.configError("\(path) is not a folder")
        }
    }

    static func isVM(_ directory: URL) -> Bool {
        let virtualizationConfig = directory.appendingPathComponent("vm.yaml").path
        return FileManager.default.fileExists(atPath: virtualizationConfig) || qemuConfigFile(in: directory) != nil
    }

    /// The VM that a path leads into: nothing else can be in a VM's directory.
    static func outerVM(of path: String) -> String? {
        var parts = path.components(separatedBy: "/")
        while parts.count > 1 {
            parts.removeLast()
            let outer = parts.joined(separator: "/")
            if isVM(vmctlHome.appendingPathComponent(outer)) { return outer }
        }
        return nil
    }

    // MARK: Moving

    /// Move a VM or folder. Makes the new one's folder if it isn't there, and
    /// removes the old one's if nothing is left in it.
    static func moveDirectory(_ path: String, to new: String) throws {
        let source = vmctlHome.appendingPathComponent(path)
        let target = vmctlHome.appendingPathComponent(new)
        // On most Macs "debian" and "Debian" are the same file, but it can
        // still be renamed from one to the other
        let onlyCaseDiffers = path.lowercased() == new.lowercased() && path != new
        guard onlyCaseDiffers || !FileManager.default.fileExists(atPath: target.path) else {
            throw VMCtlError.configError("\(new) already exists")
        }
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        guard systemRename(source.path, target.path) == 0 else {
            throw VMCtlError.configError("cannot move \(path): \(String(cString: strerror(errno)))")
        }

        var folder = source.deletingLastPathComponent()
        while folder.path.hasPrefix(vmctlHome.path + "/"), rmdir(folder.path) == 0 {
            folder.deleteLastPathComponent()
        }
    }
}

/// The system's rename(), which VMCtl has a method of the same name for. Unlike
/// FileManager's, it can change only the case of a name.
private func systemRename(_ old: String, _ new: String) -> Int32 {
    rename(old, new)
}
