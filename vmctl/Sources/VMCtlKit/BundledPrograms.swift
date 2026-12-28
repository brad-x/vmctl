import Foundation

/// QEMU and the programs beside it that vmctl.app brings along, in
/// Contents/Resources/qemu: bin, lib, libexec and share. A vmctl without them
/// (from MacPorts, Homebrew, or on Linux) uses the ones that are installed.
public enum BundledPrograms {
    /// VMCTL_PROGRAMS names another folder to use; "" for none
    static let folder: String? = {
        if let folder = ProcessInfo.processInfo.environment["VMCTL_PROGRAMS"] {
            return folder.isEmpty ? nil : folder
        }
        #if os(macOS)
        // The app and the command line tool are both in Contents/MacOS. The
        // tool is usually started through a link from elsewhere.
        guard let program = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return nil }
        let contents = program.deletingLastPathComponent().deletingLastPathComponent()
        let folder = contents.appendingPathComponent("Resources/qemu").path
        return FileManager.default.fileExists(atPath: folder + "/bin") ? folder : nil
        #else
        return nil
        #endif
    }()

    static func find(_ name: String) -> String? {
        guard let folder else { return nil }
        let program = "\(folder)/bin/\(name)"
        return FileManager.default.isExecutableFile(atPath: program) ? program : nil
    }

    static var firmware: String? { folder.map { $0 + "/share/qemu" } }

    static func contains(_ program: String) -> Bool {
        folder.map { program.hasPrefix($0 + "/") } ?? false
    }

    /// Where the bundled QEMU finds what it opens only for 3D: the program
    /// that draws for the guest, and Vulkan's driver
    static var environment: [String: String] {
        guard let folder else { return [:] }
        return ["RENDER_SERVER_EXEC_PATH": "\(folder)/libexec/virgl_render_server",
                "VK_DRIVER_FILES": "\(folder)/share/vulkan/icd.d/MoltenVK_icd.json"]
    }
}
