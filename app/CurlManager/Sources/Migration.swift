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
