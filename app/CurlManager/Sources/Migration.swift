import Foundation
import Darwin
import CryptoKit
import Security

struct MigrationEntry: Codable {
    let id: UUID
    let args: [String]
    let source: String
    let destination: String
    let directory: String
    let stage: String
    let size: Int64
    let completed: Bool
    var device: Int64? = nil
}
struct MigrationHandoff: Codable {
    let format: Int
    let ready: Bool
    let device: Int64
    let entries: [MigrationEntry]
}

// Fresh filesystem metadata, not cached URL resource values.
struct MoveFileState: Codable, Equatable {
    let size: Int64
    let device: UInt64
    let inode: UInt64
    let modified: Date?
}

struct RenameSnapshot: Codable {
    let state: MoveFileState
    let sampleHash: String
}

enum VerifiedMove {
    static func state(_ url: URL) throws -> MoveFileState {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber,
              let device = attributes[.systemNumber] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber else {
            throw CommandError("Source or destination is not an ordinary file.")
        }
        return MoveFileState(size: size.int64Value, device: device.uint64Value,
                             inode: inode.uint64Value, modified: attributes[.modificationDate] as? Date)
    }

    static func size(_ url: URL) throws -> Int64 { try state(url).size }

    static func sameVolume(_ a: URL, _ b: URL) -> Bool {
        let fm = FileManager.default
        guard let left = (try? fm.attributesOfItem(atPath: a.path))?[.systemNumber] as? NSNumber,
              let right = (try? fm.attributesOfItem(atPath: b.path))?[.systemNumber] as? NSNumber else { return false }
        return left == right
    }

    static func hash(_ url: URL) throws -> SHA256Digest {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        var h = SHA256()
        while let data = try input.read(upToCount: 4 * 1024 * 1024), !data.isEmpty { h.update(data: data) }
        return h.finalize()
    }

    // The rename is atomic and moves the same file, not a byte copy. Capture
    // fresh identity, size, mtime and three small samples for journal replay;
    // some removable filesystems synthesize a new inode when moving a file.
    static func snapshot(_ url: URL) throws -> RenameSnapshot {
        let before = try state(url)
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        let sampleBytes: Int64 = 65536
        let offsets = Array(Set([Int64(0), max(0, (before.size - sampleBytes) / 2), max(0, before.size - sampleBytes)])).sorted()
        var h = SHA256()
        for offset in offsets {
            try input.seek(toOffset: UInt64(offset))
            let count = Int(min(sampleBytes, before.size - offset))
            var remaining = count
            while remaining > 0 {
                guard let bytes = try input.read(upToCount: remaining), !bytes.isEmpty else {
                    throw CommandError("File changed while recording relocation identity.")
                }
                h.update(data: bytes); remaining -= bytes.count
            }
        }
        guard try state(url) == before else { throw CommandError("File changed while recording relocation identity.") }
        let digest = h.finalize().map { String(format: "%02x", $0) }.joined()
        return RenameSnapshot(state: before, sampleHash: digest)
    }

    static func matches(_ url: URL, snapshot expected: RenameSnapshot) throws -> Bool {
        let current = try snapshot(url)
        return current.state.size == expected.state.size &&
            current.state.device == expected.state.device &&
            (current.state.inode == expected.state.inode || current.state.modified == expected.state.modified) &&
            current.sampleHash == expected.sampleHash
    }

    // RENAME_EXCL (0x4) guarantees the target cannot be replaced. Some
    // removable filesystems don't support this operation; use verified copy
    // only when the OS explicitly reports that rename is unsupported.
    static func renameExclusive(_ source: URL, to target: URL, expected: RenameSnapshot) throws -> Bool {
        guard try matches(source, snapshot: expected) else { throw CommandError("Source changed before the atomic move.") }
        let result = source.path.withCString { from in
            target.path.withCString { to in Darwin.renamex_np(from, to, UInt32(4)) }
        }
        if result == 0 {
            guard try matches(target, snapshot: expected) else {
                throw CommandError("Rename succeeded but destination identity could not be verified; retry the pending move.")
            }
            return true
        }
        let code = errno
        if code == EXDEV || code == ENOTSUP || code == EINVAL { return false }
        throw CommandError("Atomic rename refused (errno \(code)); source preserved.")
    }

    // Cross-filesystem move: create an exclusive temporary file, fsync,
    // verify each individual invariant, and publish without overwriting.
    static func copy(_ source: URL, to target: URL, progress: (Int64) -> Void) throws -> Int64 {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: target.path),
              (try? fm.destinationOfSymbolicLink(atPath: target.path)) == nil else {
            throw CommandError("Destination filename already exists; nothing overwritten.")
        }
        if !fm.fileExists(atPath: source.path) { return 0 }
        let initial = try state(source)
        if let available = try? target.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
           Int64(available) < initial.size { throw CommandError("Insufficient destination space for verified copy.") }
        let tmp = target.deletingLastPathComponent().appendingPathComponent(".curl-manager-copy-" + UUID().uuidString)
        let fd = tmp.path.withCString { Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL, mode_t(S_IRUSR | S_IWUSR)) }
        guard fd >= 0 else { throw CommandError("Cannot create the destination copy (errno \(errno)).") }
        let out = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? out.close(); try? fm.removeItem(at: tmp) }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        var h = SHA256(), written: Int64 = 0
        while let data = try input.read(upToCount: 4 * 1024 * 1024), !data.isEmpty {
            try out.write(contentsOf: data); h.update(data: data)
            written += Int64(data.count); progress(written)
        }
        try out.synchronize()
        try out.close()
        guard written == initial.size else {
            throw CommandError("Copied \(written) bytes, expected \(initial.size); source changed or read ended early.")
        }
        let current = try state(source)
        guard current == initial else {
            throw CommandError("Source file identity, length or modification time changed during the copy.")
        }
        let copied = try size(tmp)
        guard copied == written else {
            throw CommandError("Destination copy contains \(copied) bytes, expected \(written).")
        }
        guard try hash(tmp) == h.finalize() else {
            throw CommandError("SHA-256 checksum mismatch in the destination copy.")
        }
        guard try state(source) == initial else {
            throw CommandError("Source changed during destination checksum verification.")
        }
        try fm.moveItem(at: tmp, to: target)
        return written
    }
}

// Keep sensitive URLs, cookies and headers out of plain JSON history.
protocol CommandVault: AnyObject {
    func save(_ spec: DownloadSpec, id: UUID) throws
    func load(_ id: UUID) throws -> DownloadSpec?
    func remove(_ id: UUID)
}

final class MemoryCommandVault: CommandVault {
    private var items: [UUID: DownloadSpec] = [:]
    func save(_ spec: DownloadSpec, id: UUID) throws { items[id] = spec }
    func load(_ id: UUID) throws -> DownloadSpec? { items[id] }
    func remove(_ id: UUID) { items[id] = nil }
}

final class KeychainCommandVault: CommandVault {
    private func query(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.sylwesterdigital.curl-manager.transfer",
         kSecAttrAccount as String: id.uuidString]
    }
    func save(_ spec: DownloadSpec, id: UUID) throws {
        let data = try JSONEncoder().encode(spec)
        let q = query(id)
        let changes: [String: Any] = [kSecValueData as String: data]
        var status = SecItemUpdate(q as CFDictionary, changes as CFDictionary)
        if status == errSecItemNotFound {
            var item = q
            item[kSecValueData as String] = data
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw CommandError("Could not save the transfer command in Keychain (\(status)).") }
    }
    func load(_ id: UUID) throws -> DownloadSpec? {
        var q = query(id)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw CommandError("Could not read the transfer command from Keychain (\(status)).")
        }
        return try JSONDecoder().decode(DownloadSpec.self, from: data)
    }
    func remove(_ id: UUID) { SecItemDelete(query(id) as CFDictionary) }
}

// A legacy record contains a host and path, but not any query/credentials.
// Only attempt that exact host/path over HTTPS; no guessing signed tokens.
// Prove the candidate by comparing every existing byte with a bounded Range
// response in memory. Never append an unverified response to the partial file.
struct RecoveredSource {
    let url: URL
    let total: Int64
    let prefixSize: Int64
    let validator: String?
}

enum LegacyRecovery {
    static func candidate(_ source: String) -> URL? {
        guard !source.isEmpty, !source.contains("\n"), !source.contains("\r") else { return nil }
        let slash = source.firstIndex(of: "/") ?? source.endIndex
        let host = String(source[..<slash])
        guard !host.isEmpty, host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }) else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = slash == source.endIndex ? "" : String(source[slash...])
        guard let url = components.url, url.host == host.lowercased() || url.host == host else { return nil }
        return url
    }

    static func recover(_ job: Transfer) throws -> RecoveredSource {
        guard let url = candidate(job.source) else { throw CommandError("Saved source is incomplete.") }
        return try verify(url: url, partial: URL(fileURLWithPath: job.path))
    }

    static func verify(url: URL, partial: URL, allowHTTP: Bool = false) throws -> RecoveredSource {
        guard url.scheme == "https" || (allowHTTP && url.scheme == "http" && url.host == "127.0.0.1") else {
            throw CommandError("Recovery requires HTTPS.")
        }
        let count = try VerifiedMove.size(partial)
        let input = try FileHandle(forReadingFrom: partial)
        defer { try? input.close() }
        let initial = try partial.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let comparison = PrefixComparison(input: input, bytes: count, originalURL: url, allowHTTP: allowHTTP)
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 1800
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: config, delegate: comparison, delegateQueue: queue)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("bytes=0-\(max(0, count - 1))", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        session.dataTask(with: request).resume()
        // URLSession callbacks execute on the serial delegate queue. The
        // completion semaphore synchronizes the result without a main-thread wait.
        comparison.finished.wait()
        session.finishTasksAndInvalidate()
        let result = try comparison.result.get()
        let final = try partial.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        guard initial.contentModificationDate == final.contentModificationDate,
              initial.fileSize == final.fileSize else { throw CommandError("Partial file changed during recovery.") }
        return result
    }
}

private final class PrefixComparison: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let finished = DispatchSemaphore(value: 0)
    private let input: FileHandle
    private let bytes: Int64
    private let requested: Int64
    private let originalURL: URL
    private let allowHTTP: Bool
    private var received: Int64 = 0
    private var remoteTotal: Int64?
    private var validator: String?
    private var failure: CommandError?
    private(set) var result: Result<RecoveredSource, Error> = .failure(CommandError("Source verification did not finish."))

    init(input: FileHandle, bytes: Int64, originalURL: URL, allowHTTP: Bool) {
        self.input = input
        self.bytes = bytes
        self.requested = max(1, bytes)
        self.originalURL = originalURL
        self.allowHTTP = allowHTTP
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        let url = request.url
        // No private credentials are used, and no HTTPS downgrade is allowed.
        guard url?.scheme == "https" || (allowHTTP && url?.scheme == "http" && url?.host == "127.0.0.1") else {
            failure = CommandError("Source redirected to an unsupported or insecure URL.")
            completionHandler(nil); return
        }
        var forwarded = request
        forwarded.setValue("bytes=0-\(requested - 1)", forHTTPHeaderField: "Range")
        forwarded.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        completionHandler(forwarded)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, http.statusCode == 206,
              let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
              contentRange.lowercased().hasPrefix("bytes "),
              (http.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity" else {
            failure = CommandError("Source did not return a verifiable byte range; original bytes retained.")
            completionHandler(.cancel); return
        }
        let parts = contentRange.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        let interval = parts.first?.split(separator: "-", omittingEmptySubsequences: false) ?? []
        guard parts.count == 2, interval.count == 2, Int64(interval[0]) == 0,
              Int64(interval[1]) == requested - 1, let total = Int64(parts[1]), total >= requested else {
            failure = CommandError("Source returned the wrong byte range."); completionHandler(.cancel); return
        }
        remoteTotal = total
        let tag = http.value(forHTTPHeaderField: "ETag")
        if let tag = tag, tag.hasPrefix("\""), tag.hasSuffix("\""), !tag.contains("\r"), !tag.contains("\n") {
            validator = tag
        } else if let modified = http.value(forHTTPHeaderField: "Last-Modified"),
                  !modified.contains("\r"), !modified.contains("\n") {
            validator = modified
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil, Int64(data.count) <= requested - received else {
            failure = CommandError("Source returned more bytes than requested."); dataTask.cancel(); return
        }
        do {
            if bytes > 0 {
                let local = try input.read(upToCount: data.count)
                guard local == data else { throw CommandError("Source bytes do not match the existing partial file.") }
            }
            received += Int64(data.count)
        } catch {
            failure = CommandError("Source bytes do not match the existing partial file.")
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { finished.signal() }
        if let failure = failure { result = .failure(failure); return }
        guard error == nil, let total = remoteTotal, received == requested else {
            result = .failure(CommandError("Could not verify saved source; it may require the original URL or a renewed link.")); return
        }
        result = .success(RecoveredSource(url: originalURL, total: total, prefixSize: bytes, validator: validator))
    }
}

// The path in history is authoritative. The move is recorded before any
// copying and cleared only after the destination path has committed.
struct MoveIntent: Codable {
    let source: String
    let destination: String
    let volumeUUID: String?
    let resume: Bool
    var sourceVolumeUUID: String? = nil
    var renameSnapshot: RenameSnapshot? = nil
}
