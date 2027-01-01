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

enum VerifiedMove {
    static func size(_ url: URL) throws -> Int64 {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize else {
            throw CommandError("The transfer file is not an ordinary file.")
        }
        return Int64(size)
    }
    static func hash(_ url: URL) throws -> SHA256Digest {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        var h = SHA256()
        while let data = try input.read(upToCount: 4 * 1024 * 1024), !data.isEmpty { h.update(data: data) }
        return h.finalize()
    }
    // Stop the writer before calling this. Move through an exclusive temporary
    // path, fsync, verify and publish without replacing any destination file.
    static func copy(_ source: URL, to target: URL, progress: (Int64) -> Void) throws -> Int64 {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: target.path),
              (try? fm.destinationOfSymbolicLink(atPath: target.path)) == nil else {
            throw CommandError("A file already exists at the new destination.")
        }
        if !fm.fileExists(atPath: source.path) { return 0 }
        let count = try size(source)
        let tmp = target.deletingLastPathComponent().appendingPathComponent(".curl-manager-copy-" + UUID().uuidString)
        // Exclusive creation prevents following an unexpected symlink.
        let fd = tmp.path.withCString { Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL, mode_t(S_IRUSR | S_IWUSR)) }
        guard fd >= 0 else { throw CommandError("Cannot create the destination copy.") }
        let out = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? out.close(); try? fm.removeItem(at: tmp) }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let initial = try source.resourceValues(forKeys: [.contentModificationDateKey])
        var h = SHA256(), written: Int64 = 0
        while let data = try input.read(upToCount: 4 * 1024 * 1024), !data.isEmpty {
            try out.write(contentsOf: data); h.update(data: data)
            written += Int64(data.count); progress(written)
        }
        try out.synchronize()
        try out.close()
        let end = try source.resourceValues(forKeys: [.contentModificationDateKey])
        guard written == count, try size(source) == count, initial.contentModificationDate == end.contentModificationDate,
              written == (try size(tmp)), try hash(tmp) == h.finalize() else {
            throw CommandError("Copy verification failed; original retained.")
        }
        // Foundation moveItem refuses an existing destination.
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
}
