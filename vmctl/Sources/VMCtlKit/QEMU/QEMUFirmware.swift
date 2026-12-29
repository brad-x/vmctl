import Foundation

/// Finds the UEFI firmware that came with QEMU or the Linux distribution.
struct QEMUFirmware {
    let architecture: QEMUArchitecture
    let host: QEMUHost

    private var directories: [String] {
        (host.bundledFirmware.map { [$0] } ?? []) + Self.installed
    }

    /// Where QEMU installations and distributions put firmware
    private static let installed = [
        "/usr/share/qemu",
        "/usr/share/edk2-ovmf",
        "/usr/share/OVMF",              // Debian, Ubuntu
        "/usr/share/AAVMF",             // Debian, Ubuntu (ARM)
        "/usr/share/edk2/ovmf",         // Fedora
        "/usr/share/edk2/aarch64",      // Fedora (ARM)
        "/usr/share/edk2/x64",          // Arch
        "/usr/share/ovmf",              // openSUSE
        "/opt/local/share/qemu",        // MacPorts
        "/opt/homebrew/share/qemu",     // Homebrew
        "/usr/local/share/qemu",
    ]

    /// The names of the same file differ too
    private var codeNames: [String] {
        architecture == .arm
            ? ["edk2-aarch64-code.fd", "AAVMF_CODE.fd", "QEMU_EFI.fd"]
            : ["edk2-x86_64-code.fd", "OVMF_CODE.fd", "OVMF_CODE_4M.fd"]
    }

    /// The firmware's settings, without any made yet
    private var settingsNames: [String] {
        architecture == .arm
            ? ["edk2-arm-vars.fd", "AAVMF_VARS.fd", "QEMU_VARS.fd"]
            : ["edk2-i386-vars.fd", "OVMF_VARS.fd", "OVMF_VARS_4M.fd"]
    }

    /// Secure Boot firmware, each with the settings file that holds
    /// Microsoft's keys. The two must be from the same build.
    private var secureNames: [(code: String, settings: String)] {
        if architecture == .arm {
            return [("edk2-aarch64-secure-code.fd", "edk2-arm-secure-vars.fd"),
                    ("AAVMF_CODE.secboot.fd", "AAVMF_VARS.ms.fd")]
        }
        let usual = [("edk2-x86_64-secure-code.fd", "edk2-i386-secure-vars.fd"),
                     ("OVMF_CODE_4M.secboot.fd", "OVMF_VARS_4M.ms.fd"),
                     ("OVMF_CODE.secboot.fd", "OVMF_VARS.ms.fd")]
        // The one that comes with QEMU hangs without System Management Mode, so
        // vmctl brings another. The one from qemu-utm works too.
        let withoutSMM = [("edk2-x86_64-secure-nosmm-code.fd", "edk2-i386-secure-vars.fd")]
        return host.hasSystemManagementMode ? usual : withoutSMM + usual
    }

    func codeFile(secureBoot: Bool) throws -> String {
        if secureBoot, let files = secureFiles { return files.code }
        // Without a matching settings file, the secure firmware alone will do
        // for a VM that has its settings already
        let names = secureBoot && architecture == .x86 ? secureNames.map { $0.code } : codeNames
        guard let file = firstFile(named: names) else {
            throw VMCtlError.configError(
                "no UEFI firmware for \(architecture.rawValue) found: is QEMU installed?")
        }
        return file
    }

    /// Settings to give a new VM; nil if there are none
    var settingsFile: String? { firstFile(named: settingsNames) }

    /// The same with Microsoft's keys, for Secure Boot
    var secureSettingsFile: String? { secureFiles?.settings }

    private var secureFiles: (code: String, settings: String)? {
        for directory in directories {
            for (code, settings) in secureNames
            where host.fileExists("\(directory)/\(code)") && host.fileExists("\(directory)/\(settings)") {
                return ("\(directory)/\(code)", "\(directory)/\(settings)")
            }
        }
        return nil
    }

    private func firstFile(named names: [String]) -> String? {
        for directory in directories {
            for name in names where host.fileExists("\(directory)/\(name)") {
                return "\(directory)/\(name)"
            }
        }
        return nil
    }
}
