import Foundation

/// What to choose from for some settings of a QEMU VM: for the app's menus,
/// and `vmctl options`.
public struct QEMUChoices: Codable {
    public struct Choice: Codable, Hashable {
        public var label: String
        /// What the setting gets; empty for vmctl's own choice
        public var value: String
    }

    public var architecture: String
    public var graphicsDevices: [Choice]
    public var cpuModels: [Choice]
    /// GPUs of this Mac, for 3D
    public var gpus: [Choice]

    enum CodingKeys: String, CodingKey {
        case architecture
        case graphicsDevices = "graphics_drivers"
        case cpuModels = "cpu_models"
        case gpus = "gl_devices"
    }

    /// - program: the QEMU that will run the VM, if it isn't the usual one
    public init(for architecture: QEMUArchitecture, program: String? = nil, host: QEMUHost = ThisComputer()) {
        self.architecture = architecture.rawValue
        graphicsDevices = Self.allGraphicsDevices
        let program = program ?? host.findProgram("qemu-system-\(architecture.rawValue)")
        let help = program.flatMap { programOutput($0, ["-cpu", "help"], showsErrors: false) }
        cpuModels = [Choice(label: "(default — let vmctl pick)", value: "")]
            + Self.cpuModels(fromHelp: help ?? "")
        gpus = [Choice(label: "Any GPU (macOS default)", value: "")]
        #if os(macOS)
        gpus += Self.metalGPUs()
        #endif
    }

    private static let allGraphicsDevices = [
        Choice(label: "(default — let vmctl pick)", value: ""),
        Choice(label: "virtio-vga", value: "virtio-vga"),
        Choice(label: "virtio-vga-gl (OpenGL)", value: "virtio-vga-gl"),
        Choice(label: "virtio-vga-gl + Vulkan (4G host memory)", value: "virtio-vga-gl,blob=on,venus=on,hostmem=4G"),
        Choice(label: "virtio-gpu-pci", value: "virtio-gpu-pci"),
        Choice(label: "virtio-gpu-gl-pci (OpenGL)", value: "virtio-gpu-gl-pci"),
        Choice(label: "VGA", value: "VGA"),
        Choice(label: "qxl-vga", value: "qxl-vga"),
        Choice(label: "ramfb", value: "ramfb"),
        Choice(label: "nubus-macfb", value: "nubus-macfb"),
    ]

    /// Reads the list in `-cpu help`: a name and often a description on each
    /// line, from "Available CPUs" to the next empty line.
    static func cpuModels(fromHelp help: String) -> [Choice] {
        let lines = help.components(separatedBy: "\n")
        guard let title = lines.firstIndex(where: { $0.hasPrefix("Available CPUs") }) else { return [] }
        let models = lines[(title + 1)...]
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .prefix { !$0.isEmpty }
        return models.compactMap { line in
            let parts = line.split(separator: " ", maxSplits: 1)
            let name = String(parts[0])
            // Haswell-v4 is a variant of Haswell, which is in the list too
            guard name.range(of: #"-v\d+$"#, options: .regularExpression) == nil else { return nil }
            let description = parts.count == 2 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
            // "(alias of …)" and "PVR 00080311" don't help anyone choose
            guard !description.isEmpty, !description.hasPrefix("("), !description.hasPrefix("PVR ") else {
                return Choice(label: name, value: name)
            }
            return Choice(label: "\(name)  \(description)", value: name)
        }
    }
}
