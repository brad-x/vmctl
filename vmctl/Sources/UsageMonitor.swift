import Foundation
import Darwin
import SwiftUI
import Combine

// MARK: - Sampling
//
// What a VM costs the Mac, measured where it's spent:
// - A Virtualization.framework VM runs in its own service process
//   (com.apple.Virtualization.VirtualMachine), whichever process started it.
//   That process holds the VM's disk image open, which is how it's found.
// - A QEMU VM is its QEMU process (qemuctl reports its PID).
// Memory is the process's physical footprint (Activity Monitor's "Memory"):
// guest RAM only counts once the guest has touched it. CPU is the share of
// one core the process used since the last sample.

/// One process's use.
nonisolated struct ProcessUsage: Equatable, Sendable {
    /// Percent of one core (400 = four cores busy); nil until two samples
    var cpu: Double?
    var footprint: UInt64
}

/// The whole Mac's use.
nonisolated struct HostUsage: Equatable, Sendable {
    /// Percent of all cores
    var cpu: Double?
    var memoryUsed: UInt64
    var memoryTotal: UInt64
    var cores: Int
}

/// What a running VM is, for sampling.
nonisolated struct VMProbe: Sendable {
    /// VMEntry.name or QEMUVMInfo.id
    let id: String
    /// QEMU: the QEMU process. VZ: nil (found from the disk image)
    let pid: Int?
    /// VZ: the disk image the VM's process holds open
    let disk: String?
    /// VZ: the PID of the process that runs the VM (a restart changes it)
    let hostPID: Int?
}

@MainActor
final class UsageMonitor: ObservableObject {
    static let shared = UsageMonitor()

    @Published private(set) var host: HostUsage?
    @Published private(set) var vms: [String: ProcessUsage] = [:]

    /// Samples kept for the charts: 5 minutes at one per 2 s
    static let historyLength = 150
    /// Oldest first, per running VM
    @Published private(set) var vmHistory: [String: [ProcessUsage]] = [:]
    /// Oldest first
    @Published private(set) var hostHistory: [HostUsage] = []
    /// All running VMs together, oldest first
    @Published private(set) var totalsHistory: [ProcessUsage] = []

    private let sampler = Sampler()

    /// Samples now; call every couple of seconds with the running VMs.
    func sample(_ probes: [VMProbe]) async {
        let s = sampler
        let (h, v) = await Task.detached { s.sample(probes) }.value
        if h != host { host = h }
        if v != vms { vms = v }

        func appended<T>(_ list: [T], _ x: T) -> [T] {
            Array((list + [x]).suffix(Self.historyLength))
        }
        var vh: [String: [ProcessUsage]] = [:]
        for (id, u) in v { vh[id] = appended(vmHistory[id] ?? [], u) }
        vmHistory = vh
        if let h { hostHistory = appended(hostHistory, h) }
        let t = vmTotals
        totalsHistory = appended(totalsHistory, ProcessUsage(cpu: t.cpu, footprint: t.footprint))
    }

    /// The VMs' combined use: percent of one core and bytes.
    var vmTotals: (cpu: Double?, footprint: UInt64, count: Int) {
        let all = Array(vms.values)
        let cpus = all.compactMap(\.cpu)
        return (cpus.count == all.count && !all.isEmpty ? cpus.reduce(0, +) : (all.isEmpty ? 0 : nil),
                all.reduce(0) { $0 + $1.footprint }, all.count)
    }
}

/// Holds the previous sample's counters; used from one task at a time.
private nonisolated final class Sampler: @unchecked Sendable {
    private let lock = NSLock()
    private var lastProcess: [pid_t: (cpuNS: UInt64, at: UInt64)] = [:]
    private var lastHost: (busy: UInt64, total: UInt64)?
    /// VZ VM id → (its runner's PID, the VM process)
    private var vzProcess: [String: (hostPID: Int?, pid: pid_t)] = [:]

    private static let timebase: (numer: UInt64, denom: UInt64) = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return (UInt64(info.numer), UInt64(info.denom))
    }()

    func sample(_ probes: [VMProbe]) -> (HostUsage?, [String: ProcessUsage]) {
        lock.lock(); defer { lock.unlock() }
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        var result: [String: ProcessUsage] = [:]
        var seen = Set<pid_t>()
        for probe in probes {
            guard let pid = pid(for: probe), let u = usage(pid, now: now) else { continue }
            seen.insert(pid)
            result[probe.id] = u
        }
        lastProcess = lastProcess.filter { seen.contains($0.key) }
        vzProcess = vzProcess.filter { id, _ in probes.contains { $0.id == id } }
        return (hostUsage(), result)
    }

    private func pid(for probe: VMProbe) -> pid_t? {
        if let p = probe.pid { return pid_t(p) }
        guard let disk = probe.disk else { return nil }
        if let known = vzProcess[probe.id], known.hostPID == probe.hostPID, kill(known.pid, 0) == 0 {
            return known.pid
        }
        guard let found = Self.processHolding(disk) else { return nil }
        vzProcess[probe.id] = (probe.hostPID, found)
        return found
    }

    /// The Virtualization.framework VM process with `path` open.
    private static func processHolding(_ path: String) -> pid_t? {
        var pids = [pid_t](repeating: 0, count: 64)
        let bytes = proc_listpidspath(UInt32(PROC_ALL_PIDS), 0, path, 0,
                                      &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard bytes > 0 else { return nil }
        let n = Int(bytes) / MemoryLayout<pid_t>.size
        return pids.prefix(n).first { pid in
            var name = [CChar](repeating: 0, count: 256)
            proc_name(pid, &name, UInt32(name.count))
            return String(cString: name).hasPrefix("com.apple.Virtualization")
        }
    }

    private func usage(_ pid: pid_t, now: UInt64) -> ProcessUsage? {
        var info = rusage_info_v4()
        let ok = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        guard ok == 0 else { return nil }
        // CPU times are in Mach absolute time units
        let ticks = info.ri_user_time + info.ri_system_time
        let cpuNS = ticks * Self.timebase.numer / Self.timebase.denom
        var cpu: Double?
        if let last = lastProcess[pid], now > last.at, cpuNS >= last.cpuNS {
            cpu = Double(cpuNS - last.cpuNS) / Double(now - last.at) * 100
        }
        lastProcess[pid] = (cpuNS, now)
        return ProcessUsage(cpu: cpu, footprint: info.ri_phys_footprint)
    }

    private func hostUsage() -> HostUsage? {
        let host = mach_host_self()
        // CPU: busy and total ticks of all cores since the last sample
        var load = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let r1 = withUnsafeMutablePointer(to: &load) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        var cpu: Double?
        if r1 == KERN_SUCCESS {
            let t = load.cpu_ticks
            let busy = UInt64(t.0) + UInt64(t.1) + UInt64(t.3)   // user, system, nice
            let total = busy + UInt64(t.2)                       // + idle
            if let last = lastHost, total > last.total, busy >= last.busy {
                cpu = Double(busy - last.busy) / Double(total - last.total) * 100
            }
            lastHost = (busy, total)
        }
        // Memory used as Activity Monitor counts it: app memory, wired and
        // compressed
        var vm = vm_statistics64()
        var vmCount = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let r2 = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &vmCount)
            }
        }
        guard r2 == KERN_SUCCESS else { return nil }
        let page = UInt64(vm_kernel_page_size)
        let app = UInt64(vm.internal_page_count) - min(UInt64(vm.internal_page_count), UInt64(vm.purgeable_count))
        let used = (app + UInt64(vm.wire_count) + UInt64(vm.compressor_page_count)) * page
        return HostUsage(cpu: cpu, memoryUsed: used,
                         memoryTotal: ProcessInfo.processInfo.physicalMemory,
                         cores: ProcessInfo.processInfo.activeProcessorCount)
    }
}

// MARK: - Probes

extension VMEntry {
    /// For sampling while it runs.
    var usageProbe: VMProbe? {
        guard isRunning else { return nil }
        let dirURL = URL(fileURLWithPath: dir)
        guard let cfg = try? VMCtl().loadConfig(dirURL.appendingPathComponent("vm.yaml")) else { return nil }
        let disk = cfg.vm.disk.hasPrefix("/") ? URL(fileURLWithPath: cfg.vm.disk)
            : dirURL.appendingPathComponent(cfg.vm.disk)
        return VMProbe(id: name, pid: nil, disk: disk.resolvingSymlinksInPath().path, hostPID: pid)
    }
}

extension QEMUVMInfo {
    var usageProbe: VMProbe? {
        guard isRunning, let pid else { return nil }
        return VMProbe(id: id, pid: pid, disk: nil, hostPID: nil)
    }

    /// MiB from MEMORY_SIZE_MB, which goes to QEMU's -m as written: a number
    /// of MiB ("4096") or a size with a suffix ("512M", "32G", "1.5G").
    var memoryMB: Int? { Self.megabytes(string("MEMORY_SIZE_MB")) }

    nonisolated static func megabytes(_ text: String?) -> Int? {
        guard var t = text?.trimmingCharacters(in: .whitespaces).uppercased(), !t.isEmpty else { return nil }
        if t.hasSuffix("B") && t.count > 1 && Double(t.dropLast()) == nil { t.removeLast() }   // "32GB"
        let units: [Character: Double] = ["K": 1.0 / 1024, "M": 1, "G": 1024, "T": 1024 * 1024]
        var factor = 1.0
        if let u = t.last, let f = units[u] { factor = f; t.removeLast() }
        guard let n = Double(t), n > 0 else { return nil }
        return Int((n * factor).rounded())
    }

    /// vCPUs from CPU_TOPOLOGY ("4", or "sockets=1,cores=4,threads=2").
    var vcpuCount: Int? {
        guard let t = string("CPU_TOPOLOGY"), !t.isEmpty else { return nil }
        let parts = t.split(separator: ",")
        if let first = parts.first, let n = Int(first) { return n }
        var product = 1, any = false
        for p in parts {
            let kv = p.split(separator: "=")
            if kv.count == 2, ["sockets", "cores", "threads", "dies", "clusters"].contains(kv[0]),
               let v = Int(kv[1]) {
                product *= v; any = true
            }
        }
        return any ? product : nil
    }
}

// MARK: - Views

nonisolated enum UsageFormat {
    static func bytes(_ b: UInt64) -> String {
        let gb = Double(b) / 1_073_741_824
        if gb >= 10 { return String(format: "%.0f GB", gb) }
        if gb >= 1 { return String(format: "%.1f GB", gb) }
        return String(format: "%.0f MB", Double(b) / 1_048_576)
    }

    /// "12" (GB, no unit), for "12/24 GB"
    static func gigabytes(_ b: UInt64) -> String {
        let gb = Double(b) / 1_073_741_824
        return gb >= 10 ? String(format: "%.0f", gb) : String(format: "%.1f", gb)
    }

    static func percent(_ p: Double) -> String {
        p >= 10 || p == 0 ? String(format: "%.0f%%", p) : String(format: "%.1f%%", p)
    }
}

/// Recent values as a filled area, oldest at the left, newest at the right
/// edge; slots not filled yet stay empty. Values are 0…1 (nil: no sample).
struct HistoryChart: View {
    var values: [Double?]
    var capacity: Int = UsageMonitor.historyLength
    var height: CGFloat = 32

    var body: some View {
        Canvas { ctx, size in
            let bg = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: min(4, size.height / 4))
            ctx.fill(bg, with: .color(Color.secondary.opacity(0.12)))
            guard !values.isEmpty else { return }
            let step = size.width / CGFloat(max(capacity - 1, 1))
            let start = CGFloat(capacity - values.count) * step
            func y(_ v: Double) -> CGFloat { size.height - CGFloat(max(0, min(1, v))) * size.height }
            var area = Path(), line = Path()
            var open = false
            for (i, v) in values.enumerated() {
                let x = start + CGFloat(i) * step
                guard let v else {
                    if open { area.addLine(to: CGPoint(x: x - step, y: size.height)); open = false }
                    continue
                }
                if !open {
                    area.move(to: CGPoint(x: x, y: size.height))
                    line.move(to: CGPoint(x: x, y: y(v)))
                    open = true
                } else {
                    line.addLine(to: CGPoint(x: x, y: y(v)))
                }
                area.addLine(to: CGPoint(x: x, y: y(v)))
            }
            if open, let last = values.lastIndex(where: { $0 != nil }) {
                area.addLine(to: CGPoint(x: start + CGFloat(last) * step, y: size.height))
            }
            area.closeSubpath()
            ctx.clip(to: bg)
            ctx.fill(area, with: .color(color.opacity(0.35)))
            ctx.stroke(line, with: .color(color), lineWidth: 1)
        }
        .frame(height: height)
    }

    private var color: Color {
        let latest = values.last.flatMap { $0 } ?? 0
        return latest >= 0.9 ? .red : latest >= 0.7 ? .orange : .accentColor
    }
}

/// The sidebar's summary: all running VMs together, and the whole Mac.
struct UsageSummaryView: View {
    @ObservedObject var usage = UsageMonitor.shared

    var body: some View {
        if let host = usage.host {
            let vms = usage.vmTotals
            Grid(alignment: .leading, horizontalSpacing: 6, verticalSpacing: 5) {
                GridRow {
                    Text("").gridColumnAlignment(.leading)
                    Text("CPU")
                    Text("Memory")
                }
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(.secondary)
                row(vms.count == 1 ? "1 VM" : "\(vms.count) VMs",
                    cpu: vms.cpu.map { $0 / Double(host.cores) },
                    memory: vms.footprint, of: host.memoryTotal, showTotal: false,
                    cpuHistory: usage.totalsHistory.map { $0.cpu.map { $0 / 100 / Double(host.cores) } },
                    memoryHistory: usage.totalsHistory.map { Double($0.footprint) / Double(host.memoryTotal) })
                row("This Mac", cpu: host.cpu, memory: host.memoryUsed, of: host.memoryTotal,
                    showTotal: true,
                    cpuHistory: usage.hostHistory.map { $0.cpu.map { $0 / 100 } },
                    memoryHistory: usage.hostHistory.map { Double($0.memoryUsed) / Double($0.memoryTotal) })
            }
            .font(.system(size: 11))
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .help("The last 5 minutes. CPU is a share of all of this Mac's cores. VMs' memory is what they take from this Mac now, not what they're allowed.")
        }
    }

    private func row(_ label: String, cpu: Double?, memory: UInt64, of total: UInt64,
                     showTotal: Bool, cpuHistory: [Double?], memoryHistory: [Double?]) -> some View {
        GridRow {
            Text(label).foregroundColor(.secondary).lineLimit(1)
            HStack(spacing: 4) {
                HistoryChart(values: cpuHistory, height: 12).frame(width: 26)
                Text(cpu.map(UsageFormat.percent) ?? "—")
                    .monospacedDigit()
                    .fixedSize()
                    .frame(minWidth: 28, alignment: .leading)
            }
            HStack(spacing: 4) {
                HistoryChart(values: memoryHistory, height: 12).frame(width: 26)
                Text(showTotal ? "\(UsageFormat.gigabytes(memory))/\(UsageFormat.bytes(total))"
                     : UsageFormat.bytes(memory))
                    .monospacedDigit()
                    .fixedSize()
            }
        }
    }
}

/// A VM's use, under its configuration in the detail view.
struct VMUsageSection: View {
    let id: String
    let isRunning: Bool
    /// What it's allowed
    let vcpus: Int?
    let memoryMB: Int?
    @ObservedObject var usage = UsageMonitor.shared

    private var history: [ProcessUsage] { usage.vmHistory[id] ?? [] }

    var body: some View {
        GroupBox("Usage") {
            Group {
                if !isRunning {
                    Text("Not running")
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if let u = usage.vms[id] {
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                        GridRow {
                            lbl("CPU")
                            VStack(alignment: .leading, spacing: 4) {
                                Text(cpuText(u.cpu))
                                    .font(.system(size: 11))
                                    .foregroundColor(.secondary)
                                    .monospacedDigit()
                                HistoryChart(values: history.map { $0.cpu.map { $0 / 100 / Double(max(vcpus ?? 1, 1)) } })
                            }
                        }
                        GridRow {
                            lbl("Memory")
                            VStack(alignment: .leading, spacing: 4) {
                                Text(memoryText(u.footprint))
                                    .font(.system(size: 11))
                                    .foregroundColor(.secondary)
                                    .monospacedDigit()
                                HistoryChart(values: history.map { s in
                                    memoryMB.map { Double(s.footprint) / (Double($0) * 1_048_576) }
                                })
                            }
                        }
                        GridRow {
                            Color.clear.frame(width: 1, height: 1)
                            Text("Last 5 minutes")
                                .font(.system(size: 10))
                                .foregroundColor(.secondary)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                    }
                } else {
                    Text("Measuring…")
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func cpuText(_ cpu: Double?) -> String {
        guard let cpu else { return "Measuring…" }
        let busy = String(format: "%.1f", cpu / 100)
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let mac = UsageFormat.percent(cpu / Double(cores))
        if let vcpus { return "\(busy) of \(vcpus) vCPUs busy · \(mac) of this Mac" }
        return "\(busy) cores busy · \(mac) of this Mac"
    }

    private func memoryText(_ footprint: UInt64) -> String {
        let mac = UsageFormat.percent(Double(footprint) / Double(ProcessInfo.processInfo.physicalMemory) * 100)
        if let memoryMB {
            return "\(UsageFormat.bytes(footprint)) of \(UsageFormat.bytes(UInt64(memoryMB) * 1_048_576)) · \(mac) of this Mac"
        }
        return "\(UsageFormat.bytes(footprint)) · \(mac) of this Mac"
    }

    private func lbl(_ t: String) -> some View {
        Text(t)
            .font(.system(size: 12, weight: .medium))
            .foregroundColor(.secondary)
            .frame(width: 70, alignment: .trailing)
    }
}
