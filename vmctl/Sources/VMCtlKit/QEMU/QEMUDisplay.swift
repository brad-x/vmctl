import Foundation

// What shows the VM's screen: a window on this computer, or a VNC server

extension QEMUCommandBuilder {
    mutating func addDisplay() {
        var display = showsWindow ? windowDisplay() : vncDisplay()
        if config.uses3D { display += openGLOption(for: display) }
        if kind(of: display) == "spice-app" || kind(of: display) == "spice" {
            addSpiceAgent(chardev: "spicevmc")
        } else if kind(of: display) == Self.ownWindow, arguments.list.contains("virtio-serial"),
                  host.hasChardev("qemu-vdagent", program: program) {
            // Always there, as the window can start to share the clipboard at any time
            addSpiceAgent(chardev: "qemu-vdagent,clipboard=on,mouse=off")
        }
        arguments.add("-display", display)
    }

    /// A window of vmctl's own, for which QEMU only shares the screen
    static let ownWindow = "vmctl"
    static let displaySocket = "display.sock"

    // MARK: Windows

    private mutating func windowDisplay() -> String {
        guard host.isMac else { return config.displayType ?? "gtk,show-cursor=off" }
        // Someone who asks for another kind, such as egl-headless, gets it.
        // Which kind of window it is depends on what QEMU can do.
        if let display = config.displayType, !["", "cocoa", "sdl", Self.ownWindow].contains(kind(of: display)) {
            return display
        }
        let displays = host.displays(of: program)
        if displays.contains(Self.ownWindow) {
            return "\(Self.ownWindow),socket=\(path(Self.displaySocket).asQEMUValue)"
        }
        if displays.contains("cocoa") { return cocoaWindow() }

        let port = config.vncPort.map { " on localhost:\($0)" } ?? ""
        warnings.append("\(program) can't open a window: the VM is shown over VNC\(port)")
        return vncDisplay()
    }

    /// The window of a QEMU that isn't vmctl's
    private func cocoaWindow() -> String {
        var display = config.displayType ?? ""
        if kind(of: display) != "cocoa" {
            display = "cocoa,show-cursor=off" + (config.usesRetina ? "" : ",retina=off")
        }
        if host.qemuAcceptsDisplay(display, program: program) { return display }
        // Only some builds of QEMU know this one
        return display.split(separator: ",").filter { !$0.hasPrefix("retina=") }.joined(separator: ",")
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
    private mutating func addSpiceAgent(chardev: String) {
        guard arguments.list.contains("virtio-serial") else {
            warnings.append("this kind of VM has no place for SPICE's agent: "
                + "no shared clipboard or automatic resolution")
            return
        }
        arguments.add("-chardev", "\(chardev),id=vdagent,name=vdagent")
        arguments.addDevice("virtserialport,chardev=vdagent,name=com.redhat.spice.0")
    }
}
