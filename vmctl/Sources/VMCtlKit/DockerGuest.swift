import Foundation
import Virtualization

// MARK: - Docker hosts
//
// A Docker host is an Alpine Linux VM that runs dockerd and nothing else.
// Its system lives in RAM and is rebuilt on every boot:
//
// - vmctl keeps Alpine's netboot kernel, initramfs and modloop (the kernel
//   modules, a squashfs image) in ~/.vmctl/.alpine/<version>/<arch>.
// - At start, vmctl writes the guest's configuration as an apkovl (a tar.gz
//   of /etc) into <vm dir>/guest, which is shared into the guest over
//   virtiofs (tag vmctl). Alpine's init mounts it (apkovl=vmctl:virtiofs:…),
//   unpacks the apkovl and installs the packages in /etc/apk/world into a
//   tmpfs root, so the guest always gets the newest packages of its Alpine
//   release. <vm dir>/guest/cache is the apk package cache, so packages are
//   only downloaded when they're new.
// - The VM's disk (vda) holds /var/lib/docker. The guest formats it on
//   first boot.
// - The modloop is attached as a read-only disk (vdb) and mounted over
//   /lib/modules.
// - dockerd's socket is reached over vsock port 2375; the process running
//   the VM relays <vm dir>/docker.sock to it.

/// The docker: section of a Docker host's vm.yaml.
public struct DockerSettings: Codable {
    /// Alpine release of the boot files in use ("3.25.0")
    public var alpine: String
    /// Its branch, which the guest's repositories follow ("v3.25")
    public var branch: String
    /// Mount the user's home folder at the same path in the guest
    public var share_home: Bool
    /// Minutes without docker connections or running containers after
    /// which a VM started on demand shuts down (0: never; unset: 15)
    public var idle_minutes: Int?

    public init(alpine: String, branch: String, share_home: Bool, idle_minutes: Int? = nil) {
        self.alpine = alpine; self.branch = branch; self.share_home = share_home
        self.idle_minutes = idle_minutes
    }

    public static let defaultIdleMinutes = 15

    /// The idle shutdown time in effect, in minutes (0: never).
    public var idleMinutes: Int { max(0, idle_minutes ?? Self.defaultIdleMinutes) }
}

extension VMSettings {
    /// A Docker host (os: docker in vm.yaml).
    public var isDocker: Bool { os == "docker" }
}

extension VMCtl {
    /// The vsock port dockerd's socket is relayed on in the guest.
    public static let dockerVsockPort: UInt32 = 2375

    /// The vsock port the guest powers off on when connected to. ACPI isn't
    /// enough: on Apple silicon the power button is a gpio-keys device,
    /// which Alpine's virt kernel has no driver for.
    public static let shutdownVsockPort: UInt32 = 2376

    /// The virtiofs tag of the home folder share.
    static let dockerHomeTag = "vmctl-home"

    /// The virtiofs tag of <vm dir>/guest (apkovl and package cache).
    static let dockerGuestTag = "vmctl"

    /// The virtiofs tag of the Rosetta share (Apple silicon).
    static let rosettaTag = "rosetta"

    /// Whether Rosetta for Linux can be shared into a VM: Apple silicon with
    /// Rosetta installed.
    public static var rosettaAvailable: Bool {
        #if arch(arm64)
        return VZLinuxRosettaDirectoryShare.availability == .installed
        #else
        return false
        #endif
    }

    /// Why Rosetta isn't shared, for the log.
    static var rosettaStatus: String {
        #if arch(arm64)
        return VZLinuxRosettaDirectoryShare.availability == .notInstalled
            ? "not installed (softwareupdate --install-rosetta)" : "not supported"
        #else
        return "not available on Intel Macs"
        #endif
    }

    /// Asks macOS to install Rosetta (it shows its own dialog) if it's
    /// missing on Apple silicon. Returns whether it's there afterwards.
    @discardableResult
    public static func installRosettaIfNeeded() -> Bool {
        #if arch(arm64)
        guard VZLinuxRosettaDirectoryShare.availability == .notInstalled else { return rosettaAvailable }
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            VZLinuxRosettaDirectoryShare.installRosetta { _ in done.signal() }
        }
        if Thread.isMainThread {
            while done.wait(timeout: .now()) == .timedOut {
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            }
        } else {
            done.wait()
        }
        return rosettaAvailable
        #else
        return false
        #endif
    }

    /// The folder holding a Docker host's apkovl and package cache.
    public static func dockerGuestDir(vmDir: URL) -> URL {
        vmDir.appendingPathComponent("guest")
    }

    static let alpineMirror = "https://dl-cdn.alpinelinux.org/alpine"

    /// Packages the guest installs on every boot.
    static let dockerGuestPackages = [
        "alpine-base", "ca-certificates", "chrony", "docker", "e2fsprogs", "e2fsprogs-extra", "socat",
    ]

    /// Where downloaded Alpine boot files are kept.
    public static var alpineCache: URL { vmctlHome.appendingPathComponent(".alpine") }

    /// Alpine's name for this Mac's architecture.
    static var alpineArch: String {
        #if arch(arm64)
        return "aarch64"
        #else
        return "x86_64"
        #endif
    }

    /// The socket a Docker host's dockerd is reached at on the Mac.
    public static func dockerSocket(vmDir: URL) -> URL {
        vmDir.appendingPathComponent("docker.sock")
    }

    // MARK: Boot files

    /// The newest stable Alpine release, from latest-releases.yaml:
    /// (version "3.25.0", branch "v3.25").
    static func latestAlpineRelease() throws -> (version: String, branch: String) {
        let url = "\(alpineMirror)/latest-stable/releases/\(alpineArch)/latest-releases.yaml"
        let text = try curlText(url)
        var version: String?, branch: String?
        for line in text.components(separatedBy: .newlines) {
            let l = line.trimmingCharacters(in: .whitespaces)
            if version == nil, l.hasPrefix("version:") {
                version = l.dropFirst(8).trimmingCharacters(in: .whitespaces)
            } else if branch == nil, l.hasPrefix("branch:") {
                branch = l.dropFirst(7).trimmingCharacters(in: .whitespaces)
            }
            if version != nil && branch != nil { break }
        }
        guard let version, let branch, !version.isEmpty, branch.hasPrefix("v") else {
            throw VMCtlError.configError("Couldn't read the Alpine release from \(url)")
        }
        return (version, branch)
    }

    /// The directory holding a release's boot files for this Mac.
    static func alpineBootDir(_ version: String) -> URL {
        alpineCache.appendingPathComponent(version).appendingPathComponent(alpineArch)
    }

    /// Downloads a release's netboot kernel, initramfs and modloop unless
    /// they're already there. On Apple silicon the kernel is unpacked from
    /// its EFI zboot wrapper, as Virtualization.framework needs a plain
    /// arm64 Image.
    static func fetchAlpineBootFiles(version: String, branch: String,
                                     progress: (String) -> Void) throws -> URL {
        let dir = alpineBootDir(version)
        let done = dir.appendingPathComponent(".complete")
        if FileManager.default.fileExists(atPath: done.path) { return dir }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let base = "\(alpineMirror)/\(branch)/releases/\(alpineArch)/netboot-\(version)"
        for file in ["vmlinuz-virt", "initramfs-virt", "modloop-virt"] {
            progress("Downloading Alpine \(version) \(file)…")
            try curlDownload("\(base)/\(file)", to: dir.appendingPathComponent(file))
        }
        #if arch(arm64)
        try unpackZboot(dir.appendingPathComponent("vmlinuz-virt"),
                        to: dir.appendingPathComponent("Image"))
        #endif
        FileManager.default.createFile(atPath: done.path, contents: nil)
        return dir
    }

    /// The kernel file Virtualization.framework boots.
    static func alpineKernel(in dir: URL) -> URL {
        #if arch(arm64)
        return dir.appendingPathComponent("Image")
        #else
        return dir.appendingPathComponent("vmlinuz-virt")
        #endif
    }

    /// Extracts the compressed kernel from an arm64 EFI zboot image
    /// ("MZ", "zimg" at 4, payload offset and size at 8 and 12, compression
    /// name at 0x18) and decompresses it.
    static func unpackZboot(_ src: URL, to dst: URL) throws {
        let data = try Data(contentsOf: src)
        func u32(_ at: Int) -> Int {
            Int(data[at]) | Int(data[at + 1]) << 8 | Int(data[at + 2]) << 16 | Int(data[at + 3]) << 24
        }
        guard data.count > 0x40, data[0] == 0x4d, data[1] == 0x5a,
              String(data: data[4..<8], encoding: .ascii) == "zimg" else {
            // Already a plain Image
            try? FileManager.default.removeItem(at: dst)
            try FileManager.default.copyItem(at: src, to: dst)
            return
        }
        let comp = String(decoding: data[0x18..<0x20].prefix { $0 != 0 }, as: UTF8.self)
        guard comp == "gzip" else {
            throw VMCtlError.configError("Alpine kernel is compressed with \(comp); vmctl can only unpack gzip")
        }
        let offset = u32(8), size = u32(12)
        guard offset + size <= data.count else {
            throw VMCtlError.configError("Alpine kernel \(src.path) is truncated")
        }
        let payload = FileManager.default.temporaryDirectory
            .appendingPathComponent("vmctl-zboot-\(UUID().uuidString).gz")
        try data[offset..<(offset + size)].write(to: payload)
        defer { try? FileManager.default.removeItem(at: payload) }
        FileManager.default.createFile(atPath: dst.path, contents: nil)
        let out = try FileHandle(forWritingTo: dst)
        defer { out.closeFile() }
        let gunzip = Process()
        gunzip.executableURL = URL(fileURLWithPath: "/usr/bin/gunzip")
        gunzip.arguments = ["-c", payload.path]
        gunzip.standardOutput = out
        try gunzip.run()
        gunzip.waitUntilExit()
        guard gunzip.terminationStatus == 0 else {
            throw VMCtlError.configError("Unpacking the Alpine kernel failed (gunzip \(gunzip.terminationStatus))")
        }
    }

    private static func curlText(_ url: String) throws -> String {
        let proc = Process()
        let pipe = Pipe()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        proc.arguments = ["--fail", "--silent", "--show-error", "--location", url]
        proc.standardOutput = pipe
        try proc.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            throw VMCtlError.configError("Downloading \(url) failed (curl \(proc.terminationStatus))")
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func curlDownload(_ url: String, to file: URL) throws {
        let part = file.appendingPathExtension("part")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        proc.arguments = ["--fail", "--location", "--continue-at", "-", "--progress-bar",
                          "--output", part.path, url]
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            throw VMCtlError.configError("Downloading \(url) failed (curl \(proc.terminationStatus)); run the command again to resume")
        }
        try? FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: part, to: file)
    }

    // MARK: create

    /// Creates a Docker host: downloads the newest stable Alpine's boot files
    /// (if not cached) and makes the empty data disk the guest formats on
    /// first boot.
    public func createDocker(
        name: String, cpus: Int = 4, memory: String = "4G", disk: String = "64G",
        networks: [NetworkConfig]? = nil, folder: String = "", shareHome: Bool = true,
        progress: (String) -> Void = { _ in }
    ) throws {
        if let existing = dockerHosts().first {
            throw VMCtlError.configError("There's already a Docker host, \(existing); vmctl runs one")
        }
        try checkNewName(name)
        if !folder.isEmpty && !Self.scan().folders.contains(folder) {
            throw VMCtlError.configError("\(folder) is not a folder")
        }
        let parent = folder.isEmpty ? Self.vmctlHome : Self.vmctlHome.appendingPathComponent(folder)
        let vmDir = parent.appendingPathComponent(name)
        let socket = Self.dockerSocket(vmDir: vmDir).path
        guard socket.utf8.count < 104 else {
            throw VMCtlError.configError("The Docker socket path \(socket) is too long for a Unix socket (104 bytes); use a shorter name or folder")
        }
        let memMB = try Self.parseSizeMiB(memory)
        let diskBytes = try Self.parseSizeBytes(disk)
        let nets = networks ?? [NetworkSpec.defaultShared]

        progress("Looking up the newest stable Alpine release…")
        let release = try Self.latestAlpineRelease()
        _ = try Self.fetchAlpineBootFiles(version: release.version, branch: release.branch,
                                          progress: progress)
        #if arch(arm64)
        if !Self.rosettaAvailable {
            progress("Installing Rosetta, for x86-64 images…")
            if !Self.installRosettaIfNeeded() {
                progress("Rosetta isn't installed: only arm64 images will run")
            }
        }
        #endif

        try FileManager.default.createDirectory(
            at: vmDir.appendingPathComponent("mac_addrs"), withIntermediateDirectories: true)
        do {
            let vmID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            try vmID.appending("\n").write(
                to: vmDir.appendingPathComponent("vm.uuid"), atomically: true, encoding: .utf8)

            let dataImg = vmDir.appendingPathComponent("data.img")
            FileManager.default.createFile(atPath: dataImg.path, contents: nil)
            let fh = try FileHandle(forWritingTo: dataImg)
            fh.truncateFile(atOffset: UInt64(diskBytes))
            fh.closeFile()

            var cfg = VMConfig(
                vm: VMSettings(name: name, cpus: cpus, memory_mb: memMB, disk: "data.img",
                               efi_store: "", os: "docker"),
                networks: nets)
            cfg.docker = DockerSettings(alpine: release.version, branch: release.branch,
                                        share_home: shareHome)
            try saveConfig(cfg, to: vmDir.appendingPathComponent("vm.yaml"))
            let paths = vmPaths(vmDir)
            for net in nets {
                _ = macForInterface(vmID: paths.vmID, ifname: net.name, macDir: paths.macDir)
            }
        } catch {
            try? FileManager.default.removeItem(at: vmDir)
            throw error
        }
    }

    // MARK: Settings

    /// The Docker hosts' names (vmctl makes one, but a copied VM directory
    /// could add another).
    public func dockerHosts() -> [String] {
        Self.scan().vms.compactMap { dir in
            guard let cfg = try? loadConfig(dir.appendingPathComponent("vm.yaml")),
                  cfg.vm.isDocker else { return nil }
            return cfg.vm.name
        }
    }

    /// Whether a VM's process is alive (this one's or another's).
    public func isRunning(dir: URL) -> Bool {
        guard let state = loadState(vmPaths(dir).state) else { return false }
        return Self.pidAlive(state.host_pid)
    }

    /// The size of a Docker host's data disk (/var/lib/docker), in bytes.
    public func dockerDataSize(name: String) throws -> UInt64 {
        let dir = try resolveVMDir(name)
        let cfg = try loadConfig(dir.appendingPathComponent("vm.yaml"))
        let disk = cfg.vm.disk.hasPrefix("/") ? URL(fileURLWithPath: cfg.vm.disk)
            : dir.appendingPathComponent(cfg.vm.disk)
        let attrs = try FileManager.default.attributesOfItem(atPath: disk.path)
        return (attrs[.size] as? NSNumber)?.uint64Value ?? 0
    }

    /// Changes a stopped Docker host's data disk size (grow only: the guest
    /// grows the file system at its next start) and home folder share.
    public func updateDocker(name: String, dataSize: String? = nil, shareHome: Bool? = nil,
                             idleMinutes: Int? = nil) throws {
        let dir = try resolveVMDir(name)
        let cfgPath = dir.appendingPathComponent("vm.yaml")
        var cfg = try loadConfig(cfgPath)
        guard cfg.vm.isDocker, cfg.docker != nil else {
            throw VMCtlError.configError("\(name) isn't a Docker host")
        }
        guard !isRunning(dir: dir) else {
            throw VMCtlError.configError("\(name) is running: stop it first")
        }
        if let dataSize {
            let bytes = UInt64(try Self.parseSizeBytes(dataSize))
            let current = try dockerDataSize(name: name)
            if bytes < current {
                throw VMCtlError.configError(
                    "The data disk can only grow: it's \(Self.formatSize(current)) now")
            }
            if bytes > current {
                let disk = cfg.vm.disk.hasPrefix("/") ? URL(fileURLWithPath: cfg.vm.disk)
                    : dir.appendingPathComponent(cfg.vm.disk)
                let fh = try FileHandle(forWritingTo: disk)
                defer { fh.closeFile() }
                try fh.truncate(atOffset: bytes)
            }
        }
        if shareHome != nil || idleMinutes != nil {
            if let shareHome { cfg.docker?.share_home = shareHome }
            if let idleMinutes {
                guard idleMinutes >= 0 else {
                    throw VMCtlError.configError("The idle time is in minutes, 0 or more")
                }
                cfg.docker?.idle_minutes = idleMinutes
            }
            try saveConfig(cfg, to: cfgPath)
        }
    }

    /// "64 GB", "1.5 TB", "512 MB"
    public static func formatSize(_ bytes: UInt64) -> String {
        let mb = Double(bytes) / 1_048_576
        if mb >= 1_048_576 { return String(format: "%g TB", (mb / 1_048_576 * 10).rounded() / 10) }
        if mb >= 1024 { return String(format: "%g GB", (mb / 1024 * 10).rounded() / 10) }
        return String(format: "%g MB", mb.rounded())
    }

    // MARK: Guest configuration

    /// The user's home folder, shared into the guest at the same path.
    static var hostHome: String {
        ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
    }

    /// Writes <vm dir>/guest/vmctl.apkovl.tar.gz, the guest's /etc, and
    /// makes sure the package cache folder exists.
    func writeDockerApkovl(vmCfg: VMSettings, docker: DockerSettings,
                           vmDir: URL, workDir: URL, rosetta: Bool) throws {
        let fm = FileManager.default
        let stage = workDir.appendingPathComponent("apkovl")
        try? fm.removeItem(at: stage)
        try writeDockerGuestFiles(vmCfg: vmCfg, docker: docker, rosetta: rosetta, into: stage)
        let guestDir = Self.dockerGuestDir(vmDir: vmDir)
        try fm.createDirectory(at: guestDir.appendingPathComponent("cache"),
                               withIntermediateDirectories: true)
        let tmp = guestDir.appendingPathComponent(".vmctl.apkovl.tar.gz")
        try Self.runTar(["-czf", tmp.path, "-C", stage.path, "etc"])
        let ovl = guestDir.appendingPathComponent("vmctl.apkovl.tar.gz")
        try? fm.removeItem(at: ovl)
        try fm.moveItem(at: tmp, to: ovl)
    }

    /// bsdtar, storing everything as root and without macOS metadata.
    static func runTar(_ args: [String]) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        proc.arguments = ["--uid", "0", "--gid", "0", "--uname", "root", "--gname", "root",
                          "--no-mac-metadata", "--no-xattrs"] + args
        var env = ProcessInfo.processInfo.environment
        env["COPYFILE_DISABLE"] = "1"
        proc.environment = env
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            throw VMCtlError.configError("tar \(args.joined(separator: " ")) failed (\(proc.terminationStatus))")
        }
    }

    /// The guest's host name: the VM name in lower case, letters, digits and
    /// dashes only.
    static func guestHostname(_ name: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-")
        let h = String(name.lowercased().map { allowed.contains($0) ? $0 : "-" })
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return h.isEmpty ? "docker" : String(h.prefix(63))
    }

    /// A value for a shell variable assignment, in single quotes.
    static func shellValue(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The binfmt_misc rule handing x86-64 ELF programs to Rosetta (Apple's,
    /// from "Running Intel binaries in Linux VMs with Rosetta"; the kernel
    /// decodes the \x escapes).
    static let rosettaBinfmt = ":rosetta:M::"
        + "\\x7fELF\\x02\\x01\\x01\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x02\\x00\\x3e\\x00:"
        + "\\xff\\xff\\xff\\xff\\xff\\xfe\\xfe\\x00\\xff\\xff\\xff\\xff\\xff\\xff\\xff\\xff\\xfe\\xff\\xff\\xff:"
        + "/media/rosetta/rosetta:CF"

    /// The guest's /etc, under `root`.
    func writeDockerGuestFiles(vmCfg: VMSettings, docker: DockerSettings, rosetta: Bool,
                               into root: URL) throws {
        let fm = FileManager.default
        func write(_ path: String, _ text: String, executable: Bool = false) throws {
            let url = root.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: executable ? 0o755 : 0o644], ofItemAtPath: url.path)
        }
        func link(_ path: String, to target: String) throws {
            let url = root.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: url.path, withDestinationPath: target)
        }

        let repos = ["main", "community"].map { "\(Self.alpineMirror)/\(docker.branch)/\($0)" }

        try write("etc/hostname", Self.guestHostname(vmCfg.name) + "\n")
        try write("etc/hosts", "127.0.0.1\tlocalhost \(Self.guestHostname(vmCfg.name))\n::1\tlocalhost\n")
        try write("etc/apk/world", Self.dockerGuestPackages.joined(separator: "\n") + "\n")
        try write("etc/apk/repositories", repos.joined(separator: "\n") + "\n")
        // The package cache in <vm dir>/guest, which Alpine's init has
        // mounted at /media/vmctl while it installs packages
        try link("etc/apk/cache", to: "/media/\(Self.dockerGuestTag)/cache")
        try write("etc/network/interfaces", """
            auto lo
            iface lo inet loopback

            auto eth0
            iface eth0 inet dhcp

            """)
        try write("etc/modules", "virtiofs\nvmw_vsock_virtio_transport\n")
        // Power button (ACPI shutdown from vmctl stop)
        try write("etc/acpi/PWRF/00000080", "#!/bin/sh\nexec /sbin/poweroff\n", executable: true)

        var conf = "# Written by vmctl at every start\nDATA_DEV=/dev/vda\nGUEST_TAG=\(Self.dockerGuestTag)\n"
        if docker.share_home {
            conf += "HOME_SHARE=\(Self.shellValue(Self.hostHome))\nHOME_TAG=\(Self.dockerHomeTag)\n"
        }
        if rosetta { conf += "ROSETTA_TAG=\(Self.rosettaTag)\n" }
        conf += "DOCKER_VSOCK_PORT=\(Self.dockerVsockPort)\nSHUTDOWN_VSOCK_PORT=\(Self.shutdownVsockPort)\n"
        try write("etc/vmctl/config", conf)

        try write("etc/init.d/vmctl-modloop", """
            #!/sbin/openrc-run
            # The kernel modules: Alpine's modloop image, which vmctl attaches
            # as a read-only disk

            description="Mount the kernel modules disk"

            depend() {
            \tafter dev-mount
            \tbefore checkfs fsck hwdrivers modules hwclock dev sysfs
            \tkeyword -vserver -lxc
            }

            start() {
            \tebegin "Mounting kernel modules"
            \tlocal dev
            \tdev=$(blkid | awk -F: '/TYPE="squashfs"/ { print $1; exit }')
            \tif [ -z "$dev" ]; then
            \t\teend 1 "no squashfs disk found"
            \t\treturn 1
            \tfi
            \tmkdir -p /.modloop
            \tmountinfo --quiet /.modloop || mount -t squashfs -o ro "$dev" /.modloop || { eend 1; return 1; }
            \trm -rf /lib/modules && ln -sf /.modloop/modules /lib/
            \tmkdir -p /lib/firmware
            \t[ -z "$(ls -A /lib/firmware)" ] && [ -d /lib/modules/firmware ] && ln -s /lib/modules/firmware/* /lib/firmware/ 2>/dev/null
            \teend 0
            }

            """, executable: true)

        try write("etc/init.d/vmctl-data", """
            #!/sbin/openrc-run
            # The data disk (/var/lib/docker), formatted on first boot, and
            # the folder holding the package cache on the Mac

            description="Mount the Docker data disk and the package cache"

            depend() {
            \tneed localmount
            \tafter modules
            \tbefore docker
            }

            start() {
            \t. /etc/vmctl/config
            \tif ! blkid "$DATA_DEV" | grep -q 'TYPE="ext4"'; then
            \t\tebegin "Formatting $DATA_DEV for Docker"
            \t\tmkfs.ext4 -q -L vmctl-data "$DATA_DEV"
            \t\teend $? || return 1
            \tfi
            \tmkdir -p /var/lib/docker /media/"$GUEST_TAG"
            \tmountinfo --quiet /var/lib/docker || mount -t ext4 "$DATA_DEV" /var/lib/docker || return 1
            \t# Grow into a disk that vmctl made bigger (a no-op otherwise)
            \tresize2fs "$DATA_DEV" >/dev/null 2>&1
            \tmountinfo --quiet /media/"$GUEST_TAG" || mount -t virtiofs "$GUEST_TAG" /media/"$GUEST_TAG" || return 1
            \tmkdir -p /media/"$GUEST_TAG"/cache
            \t# Keep the cache current (upgrades, a first boot without it)
            \t( apk cache -q sync >/dev/null 2>&1 & )
            \treturn 0
            }

            """, executable: true)

        try write("etc/init.d/vmctl-shares", """
            #!/sbin/openrc-run
            # Folders shared from the Mac (virtiofs)

            description="Mount folders shared from the Mac"

            depend() {
            \tneed localmount
            \tafter modules
            \tbefore docker
            }

            start() {
            \t. /etc/vmctl/config
            \tif [ -n "$ROSETTA_TAG" ]; then
            \t\t# Rosetta runs x86-64 programs. F: the kernel opens it now, so
            \t\t# it works inside containers too.
            \t\tebegin "Registering Rosetta for x86-64 programs"
            \t\tmkdir -p /media/rosetta
            \t\tmountinfo --quiet /media/rosetta || mount -t virtiofs -o ro "$ROSETTA_TAG" /media/rosetta
            \t\tmodprobe -q binfmt_misc
            \t\tmountinfo --quiet /proc/sys/fs/binfmt_misc ||
            \t\t\tmount -t binfmt_misc binfmt_misc /proc/sys/fs/binfmt_misc
            \t\t[ -e /proc/sys/fs/binfmt_misc/rosetta ] ||
            \t\t\tprintf '%s' '\(Self.rosettaBinfmt)' > /proc/sys/fs/binfmt_misc/register
            \t\teend $?
            \tfi
            \t[ -n "$HOME_SHARE" ] || return 0
            \tebegin "Mounting $HOME_SHARE"
            \tmkdir -p "$HOME_SHARE"
            \tmountinfo --quiet "$HOME_SHARE" || mount -t virtiofs "$HOME_TAG" "$HOME_SHARE"
            \teend $?
            }

            stop() {
            \t. /etc/vmctl/config
            \t[ -n "$HOME_SHARE" ] && mountinfo --quiet "$HOME_SHARE" && umount "$HOME_SHARE"
            \treturn 0
            }

            """, executable: true)

        try write("etc/init.d/vmctl-docker-vsock", """
            #!/sbin/openrc-run
            # dockerd's socket on vsock, for the Mac

            description="Relay the Docker socket to vsock"

            . /etc/vmctl/config
            command=/usr/bin/socat
            # -t: after the client half-closes (docker run closes stdin), keep
            # relaying output until dockerd ends the connection (socat's
            # default gives up after 0.5 s)
            command_args="-t 86400 VSOCK-LISTEN:${DOCKER_VSOCK_PORT},fork,reuseaddr UNIX-CONNECT:/var/run/docker.sock"
            command_background=yes
            pidfile=/run/vmctl-docker-vsock.pid

            depend() {
            \tneed docker
            }

            # dockerd's init script returns before the socket exists; until it
            # does, connections would be accepted and closed at once. vmctl
            # retries while nothing listens on the vsock port.
            start_pre() {
            \tlocal i=0
            \twhile [ ! -S /var/run/docker.sock ] && [ $i -lt 240 ]; do
            \t\tsleep 0.25
            \t\ti=$((i + 1))
            \tdone
            \t[ -S /var/run/docker.sock ] || ewarn "/var/run/docker.sock didn't appear"
            \treturn 0
            }

            """, executable: true)

        try write("etc/init.d/vmctl-shutdown", """
            #!/sbin/openrc-run
            # Powers off when vmctl connects to vsock port SHUTDOWN_VSOCK_PORT

            description="Listen for shutdown requests from vmctl"

            . /etc/vmctl/config
            command=/usr/bin/socat
            command_args="VSOCK-LISTEN:${SHUTDOWN_VSOCK_PORT},reuseaddr SYSTEM:/sbin/poweroff"
            command_background=yes
            pidfile=/run/vmctl-shutdown.pid

            depend() {
            \tafter modules
            }

            """, executable: true)

        // Runlevels. Alpine's init adds hwclock or swclock itself.
        let runlevels: [(String, [String])] = [
            ("sysinit", ["devfs", "dmesg", "mdev", "hwdrivers", "vmctl-modloop"]),
            ("boot", ["modules", "sysctl", "hostname", "bootmisc", "syslog", "networking",
                      "seedrng", "vmctl-data"]),
            ("default", ["acpid", "chronyd", "vmctl-shutdown", "vmctl-shares", "docker",
                         "vmctl-docker-vsock"]),
            ("shutdown", ["savecache", "killprocs", "mount-ro"]),
        ]
        for (level, services) in runlevels {
            try fm.createDirectory(at: root.appendingPathComponent("etc/runlevels/\(level)"),
                                   withIntermediateDirectories: true)
            for s in services {
                try link("etc/runlevels/\(level)/\(s)", to: "/etc/init.d/\(s)")
            }
        }
    }

    // MARK: VZ configuration

    /// Virtualization.framework configuration for a Docker host: Alpine's
    /// kernel booted directly, the data disk, the modloop disk, networks,
    /// the home folder share, vsock and a serial console into the log.
    func buildDockerConfiguration(
        vmCfg: VMSettings, docker: DockerSettings, vmDir: URL, diskURL: URL,
        networkAttachments: [(fileHandle: FileHandle, mac: String)],
        sharedFolders: [SharedFolderConfig], workDir: URL, logFH: FileHandle
    ) throws -> VZVirtualMachineConfiguration {
        let bootDir = Self.alpineBootDir(docker.alpine)
        guard FileManager.default.fileExists(atPath: bootDir.appendingPathComponent(".complete").path) else {
            throw VMCtlError.configError(
                "Alpine \(docker.alpine) boot files are missing from \(bootDir.path)")
        }
        let rosetta = Self.rosettaAvailable
        try writeDockerApkovl(vmCfg: vmCfg, docker: docker, vmDir: vmDir, workDir: workDir,
                              rosetta: rosetta)
        logFH.write(Data("[vmctl] Rosetta: \(rosetta ? "shared" : Self.rosettaStatus)\n".utf8))

        let config = VZVirtualMachineConfiguration()
        config.cpuCount = vmCfg.cpus
        config.memorySize = UInt64(vmCfg.memory_mb) * 1024 * 1024

        let repos = ["main", "community"].map { "\(Self.alpineMirror)/\(docker.branch)/\($0)" }
        let boot = VZLinuxBootLoader(kernelURL: Self.alpineKernel(in: bootDir))
        boot.initialRamdiskURL = bootDir.appendingPathComponent("initramfs-virt")
        boot.commandLine = [
            "console=hvc0", "ip=dhcp",
            "alpine_repo=" + repos.joined(separator: ","),
            "apkovl=\(Self.dockerGuestTag):virtiofs:/vmctl.apkovl.tar.gz",
            "modules=virtio_blk,virtiofs", "quiet",
        ].joined(separator: " ")
        // For debugging the guest's boot, e.g. "debug_init noquiet"
        if let extra = ProcessInfo.processInfo.environment["VMCTL_DOCKER_KERNEL_ARGS"], !extra.isEmpty {
            boot.commandLine += " " + extra
        }
        config.bootLoader = boot
        config.platform = VZGenericPlatformConfiguration()

        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]

        // vda: /var/lib/docker, vdb: kernel modules (read-only)
        let data = try VZDiskImageStorageDeviceAttachment(url: diskURL, readOnly: false)
        let modloop = try VZDiskImageStorageDeviceAttachment(
            url: bootDir.appendingPathComponent("modloop-virt"), readOnly: true)
        config.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: data),
                                 VZVirtioBlockDeviceConfiguration(attachment: modloop)]

        config.networkDevices = networkAttachments.map { net in
            let dev = VZVirtioNetworkDeviceConfiguration()
            dev.attachment = VZFileHandleNetworkDeviceAttachment(fileHandle: net.fileHandle)
            if let mac = VZMACAddress(string: net.mac) { dev.macAddress = mac }
            return dev
        }

        let guestShare = VZVirtioFileSystemDeviceConfiguration(tag: Self.dockerGuestTag)
        guestShare.share = VZSingleDirectoryShare(
            directory: VZSharedDirectory(url: Self.dockerGuestDir(vmDir: vmDir), readOnly: false))
        var shares: [VZDirectorySharingDeviceConfiguration] = [guestShare]
        if docker.share_home {
            let dev = VZVirtioFileSystemDeviceConfiguration(tag: Self.dockerHomeTag)
            dev.share = VZSingleDirectoryShare(
                directory: VZSharedDirectory(url: URL(fileURLWithPath: Self.hostHome), readOnly: false))
            shares.append(dev)
        }
        #if arch(arm64)
        if rosetta {
            let dev = VZVirtioFileSystemDeviceConfiguration(tag: Self.rosettaTag)
            dev.share = try VZLinuxRosettaDirectoryShare()
            shares.append(dev)
        }
        #endif
        for sf in sharedFolders {
            let dev = VZVirtioFileSystemDeviceConfiguration(tag: sf.tag)
            dev.share = VZSingleDirectoryShare(
                directory: VZSharedDirectory(url: URL(fileURLWithPath: sf.path), readOnly: false))
            shares.append(dev)
        }
        config.directorySharingDevices = shares

        config.socketDevices = [VZVirtioSocketDeviceConfiguration()]
        config.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]

        let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
        serial.attachment = VZFileHandleSerialPortAttachment(
            fileHandleForReading: Pipe().fileHandleForReading, fileHandleForWriting: logFH)
        config.serialPorts = [serial]

        try config.validate()
        return config
    }
}

// MARK: - Docker socket relay

/// Listens on a Docker host's docker.sock on the Mac and relays each
/// connection to dockerd in the guest over vsock. Connections made while the
/// guest is still booting wait for dockerd (up to `connectTimeout`).
public final class DockerRelay {
    public let socketPath: String
    private let machine: VZVirtualMachine
    private let port: UInt32
    private let connectTimeout: TimeInterval
    private let log: (String) -> Void
    private var source: DispatchSourceRead?
    /// A listening socket launchd made and owns the path of
    private let inheritedFD: Int32?
    private let lock = NSLock()
    private var active = 0
    private var lastActivity = Date()

    init(socketPath: String, machine: VZVirtualMachine, port: UInt32,
         listenFD: Int32? = nil,
         connectTimeout: TimeInterval = 180, log: @escaping (String) -> Void) {
        self.socketPath = socketPath; self.machine = machine; self.port = port
        self.inheritedFD = listenFD
        self.connectTimeout = connectTimeout; self.log = log
    }

    /// Connections open now, and when the last one closed (or opened).
    public var activity: (open: Int, last: Date) {
        lock.lock(); defer { lock.unlock() }
        return (active, lastActivity)
    }

    private func opened() { lock.lock(); active += 1; lastActivity = Date(); lock.unlock() }
    private func closed() { lock.lock(); active -= 1; lastActivity = Date(); lock.unlock() }

    public func start() throws {
        // A client that hangs up mid-write must not kill the VM's process
        signal(SIGPIPE, SIG_IGN)
        let fd: Int32
        if let inheritedFD {
            fd = inheritedFD
        } else {
            fd = try bindSocket()
        }
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global())
        src.setEventHandler { [weak self] in
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            guard let self else { close(client); return }
            self.opened()
            self.connectGuest(client: client, deadline: Date().addingTimeInterval(self.connectTimeout))
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        source = src
        log("Docker socket at \(socketPath)\(inheritedFD != nil ? " (from launchd)" : "")")
    }

    private func bindSocket() throws -> Int32 {
        try? FileManager.default.removeItem(atPath: socketPath)
        guard socketPath.utf8.count < 104 else {
            throw VMCtlError.socketError("\(socketPath) is too long for a Unix socket")
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw VMCtlError.socketError("socket(): \(String(cString: strerror(errno)))") }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            socketPath.withCString { _ = memcpy(ptr, $0, socketPath.utf8.count) }
        }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(fd, 64) == 0 else {
            let err = String(cString: strerror(errno))
            close(fd)
            throw VMCtlError.socketError("\(socketPath): \(err)")
        }
        chmod(socketPath, 0o600)
        return fd
    }

    /// Stops accepting connections. Under launchd the socket stays: new
    /// connections wait there and start the VM again.
    public func stop() {
        source?.cancel()
        source = nil
        if inheritedFD == nil {
            try? FileManager.default.removeItem(atPath: socketPath)
        }
    }

    /// Connects to the guest's vsock port, retrying until dockerd listens.
    private func connectGuest(client: Int32, deadline: Date) {
        DispatchQueue.main.async { [self] in
            if machine.state == .starting, Date() < deadline {
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
                    self.connectGuest(client: client, deadline: deadline)
                }
                return
            }
            guard machine.state == .running,
                  let dev = machine.socketDevices.first as? VZVirtioSocketDevice else {
                close(client)
                closed()
                return
            }
            dev.connect(toPort: port) { [self] result in
                switch result {
                case .success(let conn):
                    pump(client: client, guest: conn)
                case .failure:
                    if Date() < deadline {
                        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
                            self.connectGuest(client: client, deadline: deadline)
                        }
                    } else {
                        log("Docker socket: dockerd didn't answer on vsock port \(port)")
                        close(client)
                        closed()
                    }
                }
            }
        }
    }

    /// Copies bytes both ways until both sides have closed. The connection
    /// object owns the vsock descriptor, so it's kept until then.
    private func pump(client: Int32, guest: VZVirtioSocketConnection) {
        let g = guest.fileDescriptor
        var on: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(g, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let group = DispatchGroup()
        for (from, to) in [(client, g), (g, client)] {
            group.enter()
            Thread.detachNewThread {
                var buf = [UInt8](repeating: 0, count: 64 * 1024)
                copy: while true {
                    let n = read(from, &buf, buf.count)
                    if n <= 0 { break }
                    var off = 0
                    while off < n {
                        let w = buf.withUnsafeBytes { write(to, $0.baseAddress! + off, n - off) }
                        if w <= 0 { break copy }
                        off += w
                    }
                }
                shutdown(to, SHUT_WR)
                group.leave()
            }
        }
        group.notify(queue: .global()) { [self] in
            close(client)
            guest.close()
            closed()
        }
    }
}
