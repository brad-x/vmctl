import Foundation

// What shows the VM's screen: a window on this computer, or a VNC server

extension QEMUCommandBuilder {
    mutating func addDisplay() {
        var display = showsWindow ? config.displayType ?? defaultWindow : vncDisplay()
        if kind(of: display) == "sdl", host.isMac, host.isBundled(program) {
            warnings.append("the QEMU in vmctl.app has no SDL display: using QEMU's own window")
            display = defaultWindow
        }
        if kind(of: display) == Self.ownWindow {
            // Retina is up to vmctl's window: QEMU doesn't know the option
            display = display.split(separator: ",").filter { !$0.hasPrefix("retina=") }.joined(separator: ",")
            display += ",socket=\(path(Self.displaySocket).asQEMUValue)"
        }
        if config.uses3D { display += openGLOption(for: display) }
        if kind(of: display) == "spice-app" || kind(of: display) == "spice" { addSpiceAgent() }
        arguments.add("-display", display)
    }

    /// A window of vmctl's own, for which QEMU only shares the screen
    static let ownWindow = "vmctl"
    static let displaySocket = "display.sock"

    private var defaultWindow: String {
        host.isMac ? "cocoa,show-cursor=off" : "gtk,show-cursor=off"
    }

    /// The first word of a display setting: "cocoa" of "cocoa,show-cursor=off"
    private func kind(of display: String) -> String {
        String(display.prefix { $0 != "," })
    }

    // MARK: VNC

    private mutating func vncDisplay() -> String {
        guard let number = config.vncDisplay else { return "none" }
        guard config.vncPassword != nil else { return "vnc=:\(number)" }

        let secret = "secret_\(config.uuid)_vnc"
        let file = path(secret)
        vncPasswordFile = file
        arguments.add("-object", "secret,id=\(secret),file=\(file.asQEMUValue)")
        return "vnc=:\(number),password-secret=\(secret)"
    }

    // MARK: 3D

    /// A 3D graphics device needs a display that can draw 3D, and an option for it.
    private mutating func openGLOption(for display: String) -> String {
        // On a Mac it's drawn by ANGLE, which only has OpenGL ES
        let option = host.isMac ? ",gl=es" : ",gl=on"
        let kinds = host.isMac ? ["cocoa", "sdl", Self.ownWindow] : ["gtk", "sdl", "spice-app", "egl-headless"]
        if kinds.contains(kind(of: display)) { return option }
        warnings.append("the graphics device \(config.graphicsDevice ?? "") needs a "
            + "\(kinds.joined(separator: ", ")) display: the VM will probably not start")
        return ""
    }

    // MARK: SPICE

    /// The channel for SPICE's agent in the guest: it adapts the resolution
    /// to the window and shares the clipboard.
    private mutating func addSpiceAgent() {
        guard arguments.list.contains("virtio-serial") else {
            warnings.append("this kind of VM has no place for SPICE's agent: "
                + "no shared clipboard or automatic resolution")
            return
        }
        arguments.add("-chardev", "spicevmc,id=vdagent,name=vdagent")
        arguments.addDevice("virtserialport,chardev=vdagent,name=com.redhat.spice.0")
    }
}
