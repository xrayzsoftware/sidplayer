import Foundation
import CLibArchive

/// Downloads the latest HVSC archive (7z) and extracts it with
/// macOS's libarchive. Apple's `Compression` framework doesn't understand
/// 7z, and the App Sandbox forbids shelling out to /usr/bin/tar.
public final class HVSCDownloader: NSObject, @unchecked Sendable {
    public struct Phase: Sendable, Equatable {
        public enum Kind: Sendable, Equatable {
            case discoveringManifest
            case downloading(downloaded: Int64, total: Int64?)
            case extracting
            case done
        }
        public let kind: Kind
    }

    public typealias ProgressHandler = @Sendable (Phase) -> Void

    /// HVSC's manifest endpoint. Returns the 7z URL and current version.
    public static let manifestURL = URL(string: "https://hvsc.c64.org/api/v1/version/7z")!

    public override init() { super.init() }

    private struct Manifest: Decodable {
        let version: Int
        struct Pkg: Decodable { let url: URL }
        let complete: Pkg
    }

    public struct Result: Sendable {
        public let version: Int
        public let source: HVSCSource
    }

    /// Discover the latest HVSC version and its complete-archive URL.
    public func discoverLatest() async throws -> (version: Int, archiveURL: URL) {
        let (data, response) = try await URLSession.shared.data(from: Self.manifestURL)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw HVSCError.networkError("manifest HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)")
        }
        do {
            let m = try JSONDecoder().decode(Manifest.self, from: data)
            return (m.version, m.complete.url)
        } catch {
            throw HVSCError.manifestParseFailed(error.localizedDescription)
        }
    }

    /// Download + extract HVSC into `destination`. Existing contents are
    /// removed. Final layout under `destination`:
    ///   destination/C64Music/MUSICIANS/...
    ///   destination/C64Music/DOCUMENTS/Songlengths.md5
    /// (HVSC's archive packs everything inside a top-level "C64Music" dir.)
    public func downloadAndExtract(
        to destination: URL,
        progress: ProgressHandler? = nil
    ) async throws -> Result {
        let fm = FileManager.default

        progress?(.init(kind: .discoveringManifest))
        let (version, archiveURL) = try await discoverLatest()

        // 1. Download to a temp file.
        let tmp = fm.temporaryDirectory
            .appendingPathComponent("hvsc-\(version).7z", isDirectory: false)
        if fm.fileExists(atPath: tmp.path) { try? fm.removeItem(at: tmp) }
        // Remove the archive however we exit — an extraction failure
        // used to leak it in the temp directory.
        defer { try? fm.removeItem(at: tmp) }

        try await downloadFile(
            from: archiveURL,
            to: tmp,
            progress: { downloaded, total in
                progress?(.init(kind: .downloading(downloaded: downloaded, total: total)))
            }
        )

        // 2. Extract with macOS's libarchive, in-process (sandbox-safe — no
        // Process spawn) and one entry at a time.
        //
        // Extract into a sibling staging dir and swap it in only after the
        // tree validates, so a failure part-way (OOM kill, disk full, corrupt
        // archive) doesn't destroy an existing install.
        progress?(.init(kind: .extracting))
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(destination.lastPathComponent + ".partial", isDirectory: true)
        if fm.fileExists(atPath: staging.path) { try fm.removeItem(at: staging) }
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        try Self.extractArchive(at: tmp, into: staging)

        // 3. Locate the C64Music root inside the extracted tree (HVSC archives
        // wrap content in a single top-level dir, name varies by release) and
        // validate it before touching the existing install.
        let stagedRoot = try Self.locateHVSCRoot(under: staging)
        try HVSCSource(root: stagedRoot).validate()

        // 4. Swap the staged tree into place.
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        try fm.moveItem(at: staging, to: destination)
        let root = stagedRoot == staging
            ? destination
            : destination.appendingPathComponent(stagedRoot.lastPathComponent, isDirectory: true)
        let source = HVSCSource(root: root)
        try source.validate()

        progress?(.init(kind: .done))
        return Result(version: version, source: source)
    }

    /// Unpacks the 7z archive at `archiveURL` into `destination`. Rejects
    /// absolute paths and `..` components so a malicious archive can't escape
    /// the destination tree.
    ///
    /// HVSC picks its compression methods per release (#86 uses PPMd and BCJ2),
    /// so this needs a reader that covers what 7-Zip itself writes.
    static func extractArchive(at archiveURL: URL, into destination: URL) throws {
        guard let archive = archive_read_new() else {
            throw HVSCError.extractionFailed("7z: couldn't create the archive reader")
        }
        defer { archive_read_free(archive) }
        func failure() -> HVSCError {
            let reason = archive_error_string(archive).map { String(cString: $0) } ?? "unreadable archive"
            return .extractionFailed("7z: \(reason)")
        }

        guard archive_read_support_format_7zip(archive) == ARCHIVE_OK,
              archive_read_open_filename(archive, archiveURL.path, 1 << 20) == ARCHIVE_OK
        else { throw failure() }

        let fm = FileManager.default
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        var n = 0
        while true {
            n += 1
            if n % 500 == 0 { try Task.checkCancellation() }

            var next: OpaquePointer?
            let status = archive_read_next_header(archive, &next)
            if status == ARCHIVE_EOF { return }
            // A warning still yields a usable entry; anything below it doesn't.
            guard status >= ARCHIVE_WARN, let entry = next else { throw failure() }

            guard let rawName = archive_entry_pathname_utf8(entry) else {
                throw HVSCError.extractionFailed("7z: entry with an unreadable name")
            }
            let name = String(cString: rawName)
            let components = name.split(separator: "/").map(String.init)
            guard !name.hasPrefix("/"), !components.contains("..") else {
                throw HVSCError.extractionFailed("rejected unsafe path: \(name)")
            }
            guard !components.isEmpty else { continue }
            let outURL = components.reduce(destination) { $0.appendingPathComponent($1) }

            switch archive_entry_filetype(entry) {
            case S_IFDIR:
                try fm.createDirectory(at: outURL, withIntermediateDirectories: true)
            case S_IFREG:
                var data = Data()
                while true {
                    let count = archive_read_data(archive, &buffer, buffer.count)
                    // Negative covers a failed checksum as well as a bad stream.
                    guard count >= 0 else { throw failure() }
                    if count == 0 { break }
                    data.append(contentsOf: buffer[..<count])
                }
                try fm.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: outURL)
            default:
                // Symlinks, devices, etc. — HVSC archives don't use them.
                break
            }
        }
    }

    /// Walk the top level of `dir` and find the directory containing
    /// `DOCUMENTS/Songlengths.md5`. Searches one level deep.
    public static func locateHVSCRoot(under dir: URL) throws -> URL {
        let fm = FileManager.default
        let probe: (URL) -> Bool = { url in
            fm.fileExists(atPath: url.appendingPathComponent("DOCUMENTS/Songlengths.md5").path)
        }
        if probe(dir) { return dir }
        let entries = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        for entry in entries {
            if probe(entry) { return entry }
        }
        throw HVSCError.missingDirectory("HVSC root (DOCUMENTS/Songlengths.md5 not found)")
    }

    // MARK: - Streaming download with progress

    private func downloadFile(
        from url: URL,
        to destination: URL,
        progress: @escaping (Int64, Int64?) -> Void
    ) async throws {
        try? FileManager.default.removeItem(at: destination)

        // A delegate-driven download task streams to disk in the URL loading
        // system's own chunks. (Iterating `URLSession.bytes` instead vends one
        // UInt8 per `await` — ~250M suspensions for the HVSC archive.)
        let delegate = DownloadDelegate(destination: destination, onProgress: progress)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        // Cancelling the surrounding Task cancels the URL task, which then
        // completes with an error and resumes the continuation; without this
        // a cancelled download would hang the continuation forever.
        let task = session.downloadTask(with: url)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                // If cancellation already ran, store() refuses and we resume
                // here; otherwise the delegate (or cancel()) owns the resume.
                if delegate.store(cont) {
                    task.resume()
                } else {
                    cont.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            task.cancel()
            delegate.cancel()
        }
    }
}

/// Bridges a delegate-based `URLSessionDownloadTask` to async/await: streams to
/// disk efficiently, forwards throttled byte-count progress, and resumes the
/// continuation once the file is in place or on error.
private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate {
    private let destination: URL
    private let onProgress: (Int64, Int64?) -> Void
    private var nextReport: Int64 = 0
    private let reportEvery: Int64 = 512 * 1024  // 512 KB granularity
    // `continuation` is touched from the caller's thread and the session's
    // delegate queue; the lock keeps the single resume exactly-once.
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var cancelled = false

    /// Returns false (without storing) if cancel() already ran.
    func store(_ cont: CheckedContinuation<Void, Error>) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if cancelled { return false }
        continuation = cont
        return true
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(throwing: CancellationError())
    }

    private func take() -> CheckedContinuation<Void, Error>? {
        lock.lock(); defer { lock.unlock() }
        let c = continuation
        continuation = nil
        return c
    }

    init(destination: URL, onProgress: @escaping (Int64, Int64?) -> Void) {
        self.destination = destination
        self.onProgress = onProgress
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesWritten >= nextReport else { return }
        nextReport = totalBytesWritten + reportEvery
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil
        onProgress(totalBytesWritten, total)
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            resume(throwing: HVSCError.networkError("download HTTP \(http.statusCode)"))
            return
        }
        // Must move synchronously — the system deletes `location` as soon as
        // this delegate method returns.
        do {
            try FileManager.default.moveItem(at: location, to: destination)
            take()?.resume()
        } catch {
            resume(throwing: HVSCError.extractionFailed("couldn't save download: \(error.localizedDescription)"))
        }
    }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        // Success is resumed in didFinishDownloadingTo; this covers failures
        // (and is a no-op after a successful finish — continuation is nil).
        if let error { resume(throwing: HVSCError.networkError(error.localizedDescription)) }
    }

    private func resume(throwing error: Error) {
        take()?.resume(throwing: error)
    }
}
