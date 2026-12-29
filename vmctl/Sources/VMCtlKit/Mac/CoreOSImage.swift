import CryptoKit
import Foundation

/// How far the making of a Docker host is
public struct DockerProgress: Equatable, Sendable {
    public let text: String
    /// 0 to 1; nil if it can't be told
    public let fraction: Double?

    init(_ text: String, fraction: Double? = nil) {
        self.text = text
        self.fraction = fraction
    }
}

/// Fedora CoreOS as Fedora makes it for Apple's hypervisor.
///
/// The newest image is downloaded for a new Docker host, and kept in
/// ~/.vmctl/.coreos in case the system disk has to be made again. Systems made
/// from it update themselves, so it doesn't have to be the newest then.
public struct CoreOSImage {
    /// "45.20261201.3.2"
    let release: String
    let location: String
    /// Of the compressed file
    let sha256: String

    static let list = "https://builds.coreos.fedoraproject.org/streams/stable.json"
    static var folder: URL { VMCtl.vmctlHome.appendingPathComponent(".coreos") }
    /// An older one isn't used for a new Docker host
    static let maximumAge: TimeInterval = 90 * 24 * 3600

    static var architecture: String {
        #if arch(arm64)
        return "aarch64"
        #else
        return "x86_64"
        #endif
    }

    /// Find this Mac's image in Fedora's list of releases.
    init(list: Data, architecture: String = Self.architecture) throws {
        struct Stream: Decodable {
            struct Architecture: Decodable { let artifacts: [String: Artifact] }
            struct Artifact: Decodable { let release: String; let formats: [String: [String: File]] }
            struct File: Decodable { let location: String; let sha256: String }
            let architectures: [String: Architecture]
        }
        let artifact = try JSONDecoder().decode(Stream.self, from: list)
            .architectures[architecture]?.artifacts["applehv"]
        guard let artifact, let file = artifact.formats["raw.gz"]?["disk"] else {
            throw VMCtlError.configError("Fedora has no CoreOS image for this Mac at the moment")
        }
        release = artifact.release
        location = file.location
        sha256 = file.sha256
    }

    /// The disk images that are here, usually one
    private static var existing: [URL] {
        let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey])
        return (files ?? []).filter { $0.pathExtension == "raw" }
    }

    private static func isRecent(_ image: URL) -> Bool {
        let made = try? image.resourceValues(forKeys: [.creationDateKey]).creationDate
        return Date().timeIntervalSince(made ?? .distantPast) < maximumAge
    }

    /// Whether a new Docker host needs the download, to tell the user before
    public static var needsDownload: Bool { !existing.contains(where: isRecent) }
    public static let downloadSize = "about 1 GB"

    /// A disk image to copy
    static func get(newest: Bool, progress: (DockerProgress) -> Void) throws -> URL {
        let existing = existing
        if let image = existing.first(where: { !newest || isRecent($0) }) { return image }
        progress(.init("Looking up the newest Fedora CoreOS…"))
        return try oneAtATime("download.lock") {
            // Somebody else may have downloaded it while we waited
            if let image = Self.existing.first(where: isRecent) { return image }
            let file = try CoreOSImage(list: Download.data(from: list)).download(progress: progress)
            for old in existing where old != file { try? FileManager.default.removeItem(at: old) }
            return file
        }
    }

    /// Wait until no other vmctl does this, then do it.
    static func oneAtATime<Result>(_ lock: String, _ work: () throws -> Result) throws -> Result {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appendingPathComponent(lock).path
        let descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw VMCtlError.configError("cannot open \(path)") }
        defer { close(descriptor) }         // this unlocks it as well
        flock(descriptor, LOCK_EX)
        return try work()
    }

    private func download(progress: (DockerProgress) -> Void) throws -> URL {
        let compressed = Self.folder.appendingPathComponent("\(release).raw.gz")
        let unpacked = Self.folder.appendingPathComponent("\(release).unpacking")
        let file = Self.folder.appendingPathComponent("\(release).raw")
        // What is left of a cancelled download of another release
        let files = try FileManager.default.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: nil)
        for file in files where file.pathExtension == "gz" && file.lastPathComponent != compressed.lastPathComponent {
            try? FileManager.default.removeItem(at: file)
        }
        try Download.file(from: location, to: compressed) { done, size in
            let megabytes = "\(done / 1_000_000) of \(size / 1_000_000) MB"
            progress(.init("Downloading Fedora CoreOS: \(megabytes)", fraction: Double(done) / Double(size)))
        }
        defer {
            try? FileManager.default.removeItem(at: compressed)
            try? FileManager.default.removeItem(at: unpacked)
        }
        progress(.init("Checking and unpacking Fedora CoreOS…"))
        guard try Self.checksum(of: compressed) == sha256 else {
            throw VMCtlError.configError("The download of Fedora CoreOS is damaged: try again")
        }
        try Self.unpack(compressed, to: unpacked)
        try FileManager.default.moveItem(at: unpacked, to: file)
        return file
    }

    static func checksum(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        var hash = SHA256()
        while let part = try handle.read(upToCount: 4 << 20), !part.isEmpty { hash.update(data: part) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// The disk is mostly empty: dd leaves those parts out of the file.
    private static func unpack(_ compressed: URL, to file: URL) throws {
        let gunzip = Process(), dd = Process(), pipe = Pipe()
        gunzip.executableURL = URL(fileURLWithPath: "/usr/bin/gunzip")
        gunzip.arguments = ["-c", compressed.path]
        gunzip.standardOutput = pipe
        dd.executableURL = URL(fileURLWithPath: "/bin/dd")
        dd.arguments = ["of=\(file.path)", "ibs=64k", "obs=1m", "conv=sparse"]
        dd.standardInput = pipe
        dd.standardError = FileHandle.nullDevice
        try dd.run()
        try gunzip.run()
        try? pipe.fileHandleForReading.close()
        try? pipe.fileHandleForWriting.close()
        gunzip.waitUntilExit()
        dd.waitUntilExit()
        guard gunzip.terminationStatus == 0, dd.terminationStatus == 0 else {
            throw VMCtlError.configError("Cannot unpack Fedora CoreOS: is the disk full?")
        }
    }
}

/// Downloads with curl, which continues where it was when a connection breaks
enum Download {
    static func data(from url: String) throws -> Data {
        let curl = Process(), pipe = Pipe()
        curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        curl.arguments = ["--fail", "--silent", "--location", "--max-time", "60", url]
        curl.standardOutput = pipe
        try curl.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        curl.waitUntilExit()
        guard curl.terminationStatus == 0 else {
            throw VMCtlError.configError("Cannot download \(url) (curl \(curl.terminationStatus))")
        }
        return data
    }

    /// It stops when the task is cancelled. What there is by then stays, to
    /// continue the next time.
    static func file(from url: String, to file: URL, progress: (_ done: Int64, _ size: Int64) -> Void) throws {
        let size = try expectedSize(of: url)
        guard size > 0 else { throw VMCtlError.configError("Cannot download \(url)") }
        let output = try FileHandle.appending(to: file.path)
        defer { try? output.close() }
        var done = Int64(try output.offset())
        // A connection may break: go on where it was
        for _ in 1...5 where done < size {
            // curl writes to us rather than to the file, so that it ends with us
            let curl = Process(), pipe = Pipe()
            curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            curl.arguments = ["--fail", "--silent", "--location", "--speed-limit", "1", "--speed-time", "30",
                              "--continue-at", String(done), url]
            curl.standardOutput = pipe
            try curl.run()
            defer { curl.end() }
            while let data = try pipe.fileHandleForReading.read(upToCount: 1 << 20), !data.isEmpty {
                try Task.checkCancellation()
                try output.write(contentsOf: data)
                done += Int64(data.count)
                progress(min(done, size), size)
            }
        }
        guard done >= size else {
            throw VMCtlError.configError("The download of \(url) broke off: try again to continue")
        }
    }

    private static func expectedSize(of url: String) throws -> Int64 {
        let curl = Process(), pipe = Pipe()
        curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        curl.arguments = ["--fail", "--silent", "--location", "--head", "--max-time", "60",
                          "--output", "/dev/null", "--write-out", "%header{content-length}", url]
        curl.standardOutput = pipe
        try curl.run()
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        curl.waitUntilExit()
        return Int64(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }
}
