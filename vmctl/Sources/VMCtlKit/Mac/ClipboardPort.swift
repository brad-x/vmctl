import Foundation
import Virtualization

/// The clipboard of a Virtualization VM, which works with SPICE's agent in the
/// guest (spice-vdagent on Linux). Virtualization does the work.
public final class ClipboardPort {
    private let attachment = VZSpiceAgentPortAttachment()

    init() { attachment.sharesClipboard = false }

    var configuration: VZVirtioConsolePortConfiguration {
        let port = VZVirtioConsolePortConfiguration()
        port.name = VZSpiceAgentPortAttachment.spiceAgentPortName
        port.attachment = attachment
        return port
    }

    /// Whether guest and Mac can see what's copied in the other
    @MainActor public var isShared: Bool {
        get { attachment.sharesClipboard }
        set { if newValue != attachment.sharesClipboard { attachment.sharesClipboard = newValue } }
    }
}

extension VMCtl {
    public func sharesClipboard(name: String) -> Bool {
        guard let file = try? resolveVMDir(name).appendingPathComponent("vm.yaml"),
              let cfg = try? loadConfig(file) else { return false }
        return cfg.vm.clipboard ?? true
    }

    public func setClipboard(name: String, _ isOn: Bool) throws {
        let file = try resolveVMDir(name).appendingPathComponent("vm.yaml")
        var cfg = try loadConfig(file)
        cfg.vm.clipboard = isOn
        try saveConfig(cfg, to: file)
    }
}
