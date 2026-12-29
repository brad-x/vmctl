import CryptoKit
import Foundation
import Virtualization

/// The system disk of a Docker host
struct DockerSystem {
    let vmDirectory: URL

    var disk: URL { vmDirectory.appendingPathComponent("system.img") }
    var firmwareSettings: URL { vmDirectory.appendingPathComponent("system.efi") }
    /// The setup that the disk was made with
    var setupFile: URL { vmDirectory.appendingPathComponent("system.ign") }

    /// Whether the disk is there and was made with this setup
    func isMade(with setup: Data) -> Bool {
        FileManager.default.fileExists(atPath: disk.path) && (try? Data(contentsOf: setupFile)) == setup
    }

    func make(with setup: Data, from image: URL) throws {
        let files = FileManager.default
        for old in [setupFile, disk, firmwareSettings] { try? files.removeItem(at: old) }
        // On APFS a copy takes no time and no space
        try files.copyItem(at: image, to: disk)
        _ = try VZEFIVariableStore(creatingVariableStoreAt: firmwareSettings, options: .allowOverwrite)
        // Last: it says that the rest is complete
        try setup.write(to: setupFile, options: .atomic)
    }
}

extension VMCtl {
    /// Make a Docker host's system disk if there is none yet, or if it was made
    /// for other settings. This may download Fedora CoreOS (1 GB).
    public func prepareDockerSystem(name: String, progress: (String) -> Void = { _ in }) throws {
        let directory = try resolveVMDir(name)
        let file = directory.appendingPathComponent("vm.yaml")
        var cfg = try loadConfig(file)
        guard let docker = cfg.docker else { return }
        let setup = try DockerSetup(hostName: Self.guestHostname(cfg.vm.name),
                                    homeFolder: docker.share_home ? Self.hostHome : nil,
                                    hasRosetta: Self.rosettaAvailable).ignition()
        let system = DockerSystem(vmDirectory: directory)
        if !system.isMade(with: setup) {
            // The app and a docker command may both want it at the same time
            try Self.oneAtATime(CoreOSImage.folder.appendingPathComponent("lock")) {
                guard !system.isMade(with: setup) else { return }
                let image = try CoreOSImage.current(progress: progress)
                progress("Setting up the Docker host…")
                try system.make(with: setup, from: image)
            }
        }
        if docker.alpine != nil {
            cfg = try loadConfig(file)
            cfg.docker?.alpine = nil
            cfg.docker?.branch = nil
            try saveConfig(cfg, to: file)
            try? FileManager.default.removeItem(at: directory.appendingPathComponent("guest"))
            try? FileManager.default.removeItem(at: Self.vmctlHome.appendingPathComponent(".alpine"))
        }
    }

    private static func oneAtATime(_ lock: URL, _ work: () throws -> Void) throws {
        try FileManager.default.createDirectory(at: lock.deletingLastPathComponent(), withIntermediateDirectories: true)
        let descriptor = open(lock.path, O_CREAT | O_RDWR, 0o600)
        guard descriptor >= 0 else { throw VMCtlError.configError("cannot open \(lock.path)") }
        defer { close(descriptor) }         // this unlocks it as well
        flock(descriptor, LOCK_EX)
        try work()
    }
}

/// Gives the guest its setup: at its first start, CoreOS asks for it on this
/// vsock port, over HTTP.
final class IgnitionServer: NSObject, VZVirtioSocketListenerDelegate {
    static let port: UInt32 = 1024
    private let response: Data

    init(setup: Data) {
        response = Data(("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(setup.count)\r\n"
            + "Connection: close\r\n\r\n").utf8) + setup
    }

    /// The device keeps the listener, but the listener doesn't keep us.
    func listen(on device: VZVirtioSocketDevice) {
        let listener = VZVirtioSocketListener()
        listener.delegate = self
        device.setSocketListener(listener, forPort: Self.port)
    }

    func listener(_ listener: VZVirtioSocketListener, shouldAcceptNewConnection connection: VZVirtioSocketConnection,
                  from device: VZVirtioSocketDevice) -> Bool {
        let response = response
        Thread.detachNewThread {
            let guest = connection.fileDescriptor
            UnixSocket.surviveHangUp(guest)
            // read() returns what there is; FileHandle would wait for more. The
            // request itself doesn't matter: there's only one thing to ask for.
            var request = [UInt8](repeating: 0, count: 4096)
            _ = read(guest, &request, request.count)
            try? FileHandle(fileDescriptor: guest, closeOnDealloc: false).write(contentsOf: response)
            _ = read(guest, &request, request.count)    // until the guest has it all
            connection.close()
        }
        return true
    }
}
