import CryptoKit
import Foundation

/// Fedora CoreOS as Fedora makes it for Apple's hypervisor.
///
/// The newest image is downloaded when a system disk has to be made, and kept
/// in ~/.vmctl/.coreos for the next time. Systems made from it update
/// themselves, so it doesn't have to be the newest later on.
struct CoreOSImage {
    /// "45.20261201.3.2"
    let release: String
    let location: String
    /// Of the compressed file
    let sha256: String

    static let list = "https://builds.coreos.fedoraproject.org/streams/stable.json"
    static var folder: URL { VMCtl.vmctlHome.appendingPathComponent(".coreos") }
    /// An older one is replaced by a new download when it's needed again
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

    /// A disk image to copy: the one there is, or a new one.
    static func current(progress: (String) -> Void) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let existing = (try FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.creationDateKey])).filter { $0.pathExtension == "raw" }
        func age(_ file: URL) -> TimeInterval {
            let made = try? file.resourceValues(forKeys: [.creationDateKey]).creationDate
            return Date().timeIntervalSince(made ?? .distantPast)
        }
        if let recent = existing.first(where: { age($0) < maximumAge }) { return recent }

        do {
            progress("Looking up the newest Fedora CoreOS…")
            let image = try CoreOSImage(list: Download.data(from: list))
            let file = try image.download(progress: progress)
            for old in existing where old != file { try? FileManager.default.removeItem(at: old) }
            return file
        } catch {
            // No connection, for example: an old one will do
            guard let old = existing.first else { throw error }
            progress("Using the older Fedora CoreOS that is here: \(error.localizedDescription)")
            return old
        }
    }

    private func download(progress: (String) -> Void) throws -> URL {
        let compressed = Self.folder.appendingPathComponent("\(release).raw.gz")
        let unpacked = Self.folder.appendingPathComponent("\(release).unpacking")
        let file = Self.folder.appendingPathComponent("\(release).raw")
        try Download.file(from: location, to: compressed) { percent in
            progress("Downloading Fedora CoreOS \(release): \(percent) %")
        }
        defer {
            try? FileManager.default.removeItem(at: compressed)
            try? FileManager.default.removeItem(at: unpacked)
        }
        progress("Checking and unpacking Fedora CoreOS…")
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

    static func file(from url: String, to file: URL, progress: (_ percent: Int) -> Void) throws {
        let size = try expectedSize(of: url)
        let curl = Process()
        curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        curl.arguments = ["--fail", "--silent", "--location", "--retry", "5", "--continue-at", "-",
                          "--output", file.path, url]
        try curl.run()
        var last = -1
        while curl.isRunning {
            let done = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64) ?? 0
            let percent = size > 0 ? Int(done * 100 / size) : 0
            if percent != last { progress(percent) }
            last = percent
            Thread.sleep(forTimeInterval: 0.5)
        }
        guard curl.terminationStatus == 0 else {
            throw VMCtlError.configError("Cannot download \(url) (curl \(curl.terminationStatus)): try again to continue")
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
