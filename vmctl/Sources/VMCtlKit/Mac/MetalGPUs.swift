import Metal

extension QEMUChoices {
    static func metalGPUs() -> [Choice] {
        MTLCopyAllDevices().map { gpu in
            var details: [String] = []
            if gpu.isRemovable { details.append("external") }
            if gpu.isLowPower { details.append("integrated") }
            if gpu.isHeadless { details.append("headless") }
            let label = details.isEmpty ? gpu.name : "\(gpu.name)  (\(details.joined(separator: ", ")))"
            return Choice(label: label, value: gpu.name)
        }
    }
}
