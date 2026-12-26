import Foundation

// The computer itself: its board, processor, firmware and built-in devices

extension QEMUCommandBuilder {
    mutating func addMachine() throws {
        switch architecture {
        case .x86 where config.machineType != nil: try addOlderPC()
        case .x86: try addPC()
        case .arm: try addARMComputer()
        case .powerPC: addPowerMac()
        case .m68k: addQuadra()
        }
        if config.clock == "localtime" {
            arguments.add("-rtc", "base=localtime")
        }
        arguments.add("-M", machine)
        arguments.add("-cpu", config.cpuType ?? defaultCPU)
        arguments.add("-smp", config.cpuTopology ?? "cpus=1,sockets=1,cores=1,threads=1")
        arguments.addDevice(config.graphicsDevice ?? defaultGraphicsDevice)
        if architecture == .powerPC { addPowerMacSound() }
    }

    // MARK: PC

    /// A current PC with the devices a modern system has drivers for
    private mutating func addPC() throws {
        arguments.add("-nodefaults")
        arguments.addDevice("virtio-rng-pci")
        addAcceleration()
        addNoSleep()
        addSoundCard()
        addUSB(defaultVersion: "2.0")
        addOpticalDrives(besidesFirst: false)
        arguments.addDevice("virtio-scsi-pci,id=scsi")
        addGuestAgent()
        arguments.add("-boot", "menu=on")
        try addPCFirmware()
    }

    /// A machine type the user chose, usually an older PC for an older
    /// system: only the devices such a system knows
    private mutating func addOlderPC() throws {
        arguments.add("-nodefaults")
        addAcceleration()
        addNoSleep()
        addOpticalDrives(besidesFirst: false)
        arguments.add("-boot", "menu=on")
        try addPCFirmware()
    }

    private mutating func addPCFirmware() throws {
        guard config.firmwareType == "efi" else { return }      // else QEMU's BIOS
        if config.tpm == true { addTPM(device: "tpm-tis") }
        try addFirmware()
        addFirmwareSettings()
        if usesSystemManagementMode {
            // Only the firmware may write its settings
            arguments.add("-global", "driver=cfi.pflash01,property=secure,value=on")
        }
    }

    /// Without this, a guest that goes to sleep doesn't wake up.
    private mutating func addNoSleep() {
        arguments.add("-global", "PIIX4_PM.disable_s3=1")
        arguments.add("-global", "ICH9-LPC.disable_s3=1")
    }

    /// Secure Boot firmware for PCs stops at its logo without System
    /// Management Mode. Hypervisor.framework on Intel Macs has no such mode,
    /// but there the firmware from qemu-utm works without it.
    private var usesSystemManagementMode: Bool {
        let runsOnHypervisorFramework = host.isMac && host.processor == "x86_64"
        return architecture == .x86 && config.firmwareType == "efi"
            && config.secureBoot == true && !runsOnHypervisorFramework
    }

    // MARK: ARM

    private mutating func addARMComputer() throws {
        arguments.add("-nodefaults")
        addAcceleration()
        addSoundCard()
        addUSB(defaultVersion: "3.0")
        addOpticalDrives(besidesFirst: false)
        arguments.addDevice("virtio-scsi-pci,id=scsi")
        addGuestAgent()
        arguments.addDevice("virtio-rng-pci")
        addFirmwareSettings()
        if config.tpm == true {
            // Windows wants this kind, which not every QEMU has
            let hasCRB = host.qemuHasDevice("tpm-crb-device", program: program)
            addTPM(device: hasCRB ? "tpm-crb-device" : "tpm-tis-device")
        }
        try addFirmware()
    }

    // MARK: Older Macs

    private mutating func addPowerMac() {
        arguments.add("-nodefaults")
        arguments.add("-accel", "tcg,tb-size=256")
        arguments.add("-prom-env", "auto-boot?=true")
        arguments.add("-prom-env", "boot-args=-v")
        arguments.add("-prom-env", "vga-ndrv?=true")
        addOpticalDrives(besidesFirst: false)
        arguments.add("-usb")
        arguments.addDevice("usb-mouse")
        arguments.addDevice("usb-kbd")
        // c is the disk, d the CD
        arguments.add("-boot", bootOrder.disc == nil ? "order=cd" : "order=dc")
    }

    /// UTM's QEMU gives Power Macs a sound chip, Screamer. It needs to be told
    /// where the sound goes, or QEMU doesn't start.
    private mutating func addPowerMacSound() {
        let board = machine.prefix { $0 != "," }
        let isSetByUser = (config.customArguments ?? []).contains { $0.contains("screamer.audiodev") }
        guard board == "mac99" || board == "g3beige", !isSetByUser,
              host.qemuHasDevice("screamer", program: program) else { return }
        arguments.add("-audiodev", audioOutput)
        arguments.add("-global", "screamer.audiodev=coreaudio0")
    }

    private mutating func addQuadra() {
        arguments.add("-accel", "tcg,tb-size=256")
        arguments.add("-bios", path("Quadra800.ROM"))
        arguments.add("-g", "1152x870x8")
        arguments.add("-drive", "if=mtd,format=raw,file=\(path("pram.img").asQEMUValue)")
        addOpticalDrives(besidesFirst: false)
    }

    // MARK: What it is when the config doesn't say

    private var machine: String {
        switch architecture {
        case .x86:
            let machine = config.machineType ?? "q35,vmport=off,i8042=off,hpet=off"
            let addsSMM = usesSystemManagementMode && !machine.contains("smm=")
            return addsSMM ? machine + ",smm=on" : machine
        case .arm: return config.machineType ?? "virt"
        case .powerPC: return config.machineType ?? "mac99,via=pmu"
        case .m68k: return config.machineType ?? "q800"
        }
    }

    private var defaultCPU: String {
        // "host", this computer's own processor, needs a guest of the same kind
        let isSameKind = host.processor == architecture.rawValue
        switch architecture {
        case .x86: return isSameKind ? "host" : "Haswell-noTSX"
        case .arm: return isSameKind ? "host" : "max"
        case .powerPC: return "750"
        case .m68k: return "m68040"
        }
    }

    private var defaultGraphicsDevice: String {
        switch architecture {
        case .x86: return "virtio-vga"
        case .arm: return "ramfb"
        case .powerPC: return "VGA"
        case .m68k: return "nubus-macfb"
        }
    }

    // MARK: Parts that several kinds have

    /// QEMU takes the first of these that works for the guest: the hypervisor
    /// for its own kind of processor, emulation (TCG) for all others.
    private mutating func addAcceleration() {
        arguments.add("-accel", host.isMac ? "hvf" : "kvm")
        arguments.add("-accel", "tcg,tb-size=2048")
    }

    private mutating func addSoundCard() {
        arguments.addDevice("intel-hda")
        arguments.addDevice("hda-duplex,audiodev=coreaudio0")
    }

    /// Where the sound card's sound goes. (Older Macs have none, see above.)
    mutating func addAudioOutput() {
        if architecture == .x86 || architecture == .arm {
            arguments.add("-audiodev", audioOutput)
        }
    }

    /// "coreaudio0" is only a name, which existing VMs' custom arguments may
    /// refer to. PulseAudio is also how to reach PipeWire.
    private var audioOutput: String {
        host.isMac ? "coreaudio,id=coreaudio0,driver=coreaudio" : "pulseaudio,id=coreaudio0,driver=pa"
    }

    /// The USB controller with a keyboard and a pointer. Its first bus is
    /// usb-controller-0.0 whatever the version.
    private mutating func addUSB(defaultVersion: String) {
        var version = config.usbVersion ?? defaultVersion
        if !["1.1", "2.0", "3.0"].contains(version) {
            warnings.append("unknown USB version \(version): using \(defaultVersion)")
            version = defaultVersion
        }
        switch version {
        case "1.1":
            // The one that Windows 95 and other old systems know
            arguments.addDevice("piix3-usb-uhci,id=usb-controller-0")
        case "3.0":
            arguments.addDevice("qemu-xhci,id=usb-controller-0")
        default:
            // A USB 2 controller only handles fast devices. Three USB 1
            // controllers on the same ports handle the slow ones.
            arguments.addDevice("ich9-usb-ehci1,id=usb-controller-0")
            for number in 1...3 {
                arguments.addDevice("ich9-usb-uhci\(number),masterbus=usb-controller-0.0,"
                    + "firstport=\((number - 1) * 2),multifunction=on")
            }
        }
        // A tablet tells the guest where the pointer is, a mouse how far it
        // moved. The tablet is nicer, but older systems can't use it.
        let pointer = config.usbTablet == true ? "usb-tablet" : "usb-mouse"
        arguments.addDevice("\(pointer),bus=usb-controller-0.0")
        arguments.addDevice("usb-kbd,bus=usb-controller-0.0")
    }

    /// The channel for the guest agent, a program that can run in the guest
    private mutating func addGuestAgent() {
        let socket = path("guest-agent.sock").asQEMUValue
        arguments.addDevice("virtio-serial")
        arguments.add("-chardev", "socket,path=\(socket),server=on,wait=off,id=qga0")
        arguments.addDevice("virtserialport,chardev=qga0,name=org.qemu.guest_agent.0")
    }

    /// The TPM is a program of its own, swtpm, that listens on this socket.
    private mutating func addTPM(device: String) {
        let socket = path("tpm/swtpm-socket").asQEMUValue
        arguments.add("-chardev", "socket,id=chrtpm,path=\(socket)")
        arguments.add("-tpmdev", "emulator,id=tpm0,chardev=chrtpm")
        arguments.addDevice("\(device),tpmdev=tpm0")
    }

    private mutating func addFirmware() throws {
        let file = try config.customFirmwarePath
            ?? QEMUFirmware(architecture: architecture, host: host)
                .codeFile(secureBoot: config.secureBoot == true)
        arguments.add("-drive", "if=pflash,format=raw,unit=0,file=\(file.asQEMUValue),readonly=on")
    }

    /// UEFI keeps its settings, such as the boot order, in a file of the VM.
    private mutating func addFirmwareSettings() {
        arguments.add("-drive", "if=pflash,format=raw,unit=1,file=\(path("efi_vars.fd").asQEMUValue)")
    }
}
