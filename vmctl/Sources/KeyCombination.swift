import AppKit

/// Keys to press together in a guest. Most of them macOS or vmctl would keep.
struct KeyCombination {
    let name: String
    /// By their places on a Mac's keyboard (kVK_...), in the order to press them
    let keys: [UInt16]
    /// Whether a menu has a line above it
    var startsGroup = false

    private static let control: UInt16 = 0x3b, option: UInt16 = 0x3a, command: UInt16 = 0x37
    private static let escape: UInt16 = 0x35, forwardDelete: UInt16 = 0x75, q: UInt16 = 0x0c
    private static let power: UInt16 = 0x7f

    /// For Windows, Linux and other systems for PCs
    static let forPC: [KeyCombination] = {
        let functionKeys: [UInt16] = [0x7a, 0x78, 0x63, 0x76, 0x60, 0x61]
        return [KeyCombination(name: "Ctrl-Alt-Delete", keys: [control, option, forwardDelete]),
                KeyCombination(name: "Windows Key", keys: [command])]
            + functionKeys.enumerated().map { number, key in
                KeyCombination(name: "Ctrl-Alt-F\(number + 1)", keys: [control, option, key], startsGroup: number == 0)
            }
    }()

    private static let forceQuit = KeyCombination(name: "Force Quit (⌥⌘⎋)", keys: [command, option, escape])

    /// For macOS in a Virtualization VM
    static let forMacOS = [forceQuit, KeyCombination(name: "Lock Screen (⌃⌘Q)", keys: [control, command, q])]

    /// For the PowerPC and 68k Macs, whose keyboards have a power key
    static let forOldMac = [
        forceQuit,
        KeyCombination(name: "Power Key", keys: [power]),
        KeyCombination(name: "Restart (⌃⌘Power)", keys: [control, command, power], startsGroup: true),
    ]

    /// How long keys stay down. Guests that look only now and then miss
    /// shorter ones.
    static let duration = Duration.milliseconds(80)

    // MARK: As events

    /// The events of a keyboard on which someone presses these keys, and
    /// releases them again
    func events(in window: NSWindow?) -> (press: [NSEvent], release: [NSEvent]) {
        var flags: NSEvent.ModifierFlags = []
        func event(_ key: UInt16, down: Bool) -> NSEvent? {
            let modifier = Self.modifiers[key]
            if let modifier { if down { flags.formUnion(modifier) } else { flags.subtract(modifier) } }
            return NSEvent.keyEvent(with: modifier != nil ? .flagsChanged : down ? .keyDown : .keyUp,
                                    location: .zero, modifierFlags: flags,
                                    timestamp: ProcessInfo.processInfo.systemUptime,
                                    windowNumber: window?.windowNumber ?? 0, context: nil,
                                    characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: key)
        }
        let press = keys.compactMap { event($0, down: true) }
        return (press, keys.reversed().compactMap { event($0, down: false) })
    }

    /// Each with the flag of the left one (NX_DEVICEL...KEYMASK in IOLLEvent.h)
    private static let modifiers: [UInt16: NSEvent.ModifierFlags] = [
        control: [.control, .init(rawValue: 0x1)],
        option: [.option, .init(rawValue: 0x20)],
        command: [.command, .init(rawValue: 0x8)],
    ]
}
