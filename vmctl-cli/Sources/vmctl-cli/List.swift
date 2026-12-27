import Foundation
import ArgumentParser
import VMCtlKit

// MARK: - list

struct List: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "List all VMs in ~/.vmctl (and its folders)")

    @Flag(name: .long, help: "Output as JSON")
    var json = false

    func run() throws {
        let ctl = VMCtl()
        let dirs = VMCtl.scan().vms

        var results: [VMEntry] = []
        var seen = Set<String>()

        for dir in dirs {
            let cfgPath = dir.appendingPathComponent("vm.yaml")
            guard FileManager.default.fileExists(atPath: cfgPath.path) else { continue }
            let real = dir.resolvingSymlinksInPath().path
            guard !seen.contains(real) else { continue }
            seen.insert(real)

            guard let cfg = try? ctl.loadConfig(cfgPath) else { continue }
            let paths = ctl.vmPaths(dir)

            // MAC addresses from disk
            var macs: [String: String] = [:]
            if let macFiles = try? FileManager.default.contentsOfDirectory(
                at: paths.macDir, includingPropertiesForKeys: nil
            ) {
                for f in macFiles where f.pathExtension == "mac" {
                    let stem = f.deletingPathExtension().lastPathComponent
                    let ifname = stem.contains("_")
                        ? String(stem.split(separator: "_", maxSplits: 1).last!)
                        : stem
                    macs[ifname] = (try? String(contentsOf: f, encoding: .utf8))?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                }
            }

            var status = "stopped"
            var pid: Int?
            var startedAt: String?
            var ips: [String: String] = [:]

            if let state = ctl.loadState(paths.state) {
                if pidAlive(state.host_pid) {
                    status = "running"
                    pid = state.host_pid
                    startedAt = state.started_at
                    #if os(macOS)
                    for net in state.networks {
                        if let ip = VMCtl.lookupIP(forMAC: net.mac) {
                            ips[net.name] = ip
                        }
                    }
                    #endif
                } else {
                    ctl.clearState(paths.state)
                }
            }

            let ifaces = Dictionary(uniqueKeysWithValues: macs.map { k, v in
                (k, VMEntry.InterfaceInfo(mac: v, ip: ips[k]))
            })

            results.append(VMEntry(
                name: cfg.vm.name, dir: dir.path, status: status, pid: pid,
                started_at: startedAt, cpus: cfg.vm.cpus, memory_mb: cfg.vm.memory_mb,
                interfaces: ifaces, shared_folders: cfg.shared_folders,
                folder: VMCtl.folder(of: dir), os: cfg.vm.os,
                cdroms: cfg.opticalDriveList, cdromBootSupported: cfg.discBootSupported))
        }

        results += VMCtl().qemuVMs().map(entry(for:))

        if results.isEmpty { print("No VMs found in \(VMCtl.vmctlHome.path)"); return }

        if json {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try enc.encode(results)
            print(String(data: data, encoding: .utf8)!)
            return
        }

        // Table output. The name column fits the longest name ("Folder/Name").
        func path(_ vm: VMEntry) -> String { vm.folder.map { "\($0)/\(vm.name)" } ?? vm.name }
        let nameWidth = max(20, (results.map { path($0).count }.max() ?? 0) + 2)
        let hdr = row(("NAME",nameWidth), ("KIND",6), ("STATUS",10), ("PID",8), ("CPUS",6),
                       ("MEM MB",8), ("INTERFACE",10), ("MAC",20), ("IP",0))
        print(hdr)
        print(String(repeating: "─", count: hdr.count))

        for vm in results {
            let ifaces = vm.sortedInterfaces
            if ifaces.isEmpty {
                print(row(
                    (path(vm), nameWidth), (vm.kind, 6), (vm.status, 10),
                    (vm.pid.map(String.init) ?? "", 8),
                    (vm.cpus.map(String.init) ?? "", 6),
                    (vm.memory_mb.map(String.init) ?? "", 8)))
            } else {
                for (i, iface) in ifaces.enumerated() {
                    if i == 0 {
                        print(row(
                            (path(vm), nameWidth), (vm.kind, 6), (vm.status, 10),
                            (vm.pid.map(String.init) ?? "", 8),
                            (vm.cpus.map(String.init) ?? "", 6),
                            (vm.memory_mb.map(String.init) ?? "", 8),
                            (iface.name, 10), (iface.mac, 20),
                            (iface.ip ?? "", 0)))
                    } else {
                        print(row(
                            ("", nameWidth), ("", 6), ("", 10), ("", 8), ("", 6), ("", 8),
                            (iface.name, 10), (iface.mac, 20),
                            (iface.ip ?? "", 0)))
                    }
                }
            }
        }
    }

    /// A QEMU VM as a row of the list
    private func entry(for vm: QEMUVM) -> VMEntry {
        var status = "stopped", pid: Int?
        switch vm.state {
        case .stopped: break
        case .running(let number): (status, pid) = ("running", number)
        case .shuttingDown(let number): (status, pid) = ("stopping", number)
        }
        var interfaces: [String: VMEntry.InterfaceInfo] = [:]
        for (number, network) in (vm.config.networks ?? []).enumerated() where network.mode != "none" {
            let mac = vm.macAddress(of: network)
            var ip: String?
            #if os(macOS)
            if pid != nil { ip = VMCtl.lookupIP(forMAC: mac) }
            #endif
            interfaces["net\(number)"] = VMEntry.InterfaceInfo(mac: mac, ip: ip)
        }
        // A plain number is in MB, as QEMU has it
        let memory = vm.config.memorySize.flatMap { try? VMCtl.parseSizeMiB($0) }
        return VMEntry(
            name: vm.directory.lastPathComponent, dir: vm.directory.path, status: status, pid: pid,
            started_at: nil, cpus: vm.config.cpuCount, memory_mb: memory,
            interfaces: interfaces, shared_folders: nil, folder: VMCtl.folder(of: vm.directory),
            cdroms: vm.config.opticalDrives, cdromBootSupported: vm.discBootSupported,
            kind: "qemu")
    }
}
