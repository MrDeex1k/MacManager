import CryptoKit
import Foundation

/// Ciphertext generations. Each has its own file names, key and authenticated context, so a
/// v1 file can never be opened as v2 (or the reverse) and an interrupted migration never
/// overwrites the original ciphertext.
enum ClipboardCipherFormat: Int, CaseIterable, Sendable {
    /// Secure Enclave P256-derived key (read-only), files `<id>.payload` and `<id>.preview`.
    case v1 = 1
    /// Random data key wrapped by a Secure Enclave ML-KEM-768 envelope, files `<id>.payload2`
    /// and `<id>.preview2`.
    case v2 = 2

    func fileExtension(_ role: ClipboardPayloadRole) -> String {
        switch self {
        case .v1: role.rawValue
        case .v2: role.rawValue + "2"
        }
    }

    /// Binds the ciphertext to its record ID, role and format version.
    func authenticatedData(_ id: UUID, role: ClipboardPayloadRole) -> Data {
        switch self {
        case .v1: Data("\(id.uuidString):\(role.rawValue):1".utf8)
        case .v2: Data("MacManager.clipboard|v2|\(id.uuidString)|\(role.rawValue)".utf8)
        }
    }
}

enum ClipboardPayloadRole: String, CaseIterable, Sendable { case payload, preview }

/// File encoding and authenticated payloads, called only by the repository actor.
struct ClipboardPayloadStore {
    static let managedExtensions: Set<String> = Set(ClipboardCipherFormat.allCases.flatMap { format in
        ClipboardPayloadRole.allCases.map { format.fileExtension($0) }
    }).union(["pending"])

    let directory: URL
    private let files = FileManager.default
    func fileURL(_ id: UUID, role: ClipboardPayloadRole, format: ClipboardCipherFormat) -> URL {
        directory.appendingPathComponent("\(id.uuidString).\(format.fileExtension(role))")
    }

    /// Every ciphertext name a live record may own, in both formats. A migrated record keeps
    /// its v1 files until its v2 copy verifies, so neither set may be treated as an orphan.
    func protectedNames(_ records: [ClipboardRecord]) -> Set<String> {
        Set(records.flatMap { record in
            ClipboardCipherFormat.allCases.flatMap { format in
                ClipboardPayloadRole.allCases.map { fileURL(record.id, role: $0, format: format).lastPathComponent }
            }
        })
    }

    func removeOrphans(records: [ClipboardRecord]) throws {
        let validNames = protectedNames(records)
        for url in try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            if Self.managedExtensions.contains(url.pathExtension), !validNames.contains(url.lastPathComponent) {
                try files.removeItem(at: url)
            }
        }
    }

    /// True if any v2 ciphertext, finished or pending, exists whose name does not belong to one
    /// of `staging`. Its key must then never be replaced.
    func containsCurrentFormatFiles(excluding staging: Set<UUID> = []) throws -> Bool {
        let current = Set(ClipboardPayloadRole.allCases.map { ClipboardCipherFormat.v2.fileExtension($0) })
        return try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).contains { url in
            let name = url.pathExtension == "pending" ? url.deletingPathExtension() : url
            guard current.contains(name.pathExtension) else { return false }
            // Only an exact `<id>.<extension>` name is attributed to a record.
            guard let id = UUID(uuidString: name.deletingPathExtension().lastPathComponent) else { return true }
            return !staging.contains(id)
        }
    }

    /// Makes completed renames in the directory durable. Called before SQLite refers to a new
    /// file and before any older copy is removed.
    func synchronizeDirectory() throws {
        let descriptor = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw ClipboardFailure.storage }
        defer { close(descriptor) }
        // F_FULLFSYNC flushes the drive cache too; fall back to fsync where it is unsupported.
        guard fcntl(descriptor, F_FULLFSYNC) == 0 || fsync(descriptor) == 0 else { throw ClipboardFailure.storage }
    }

    func exists(_ id: UUID, role: ClipboardPayloadRole, format: ClipboardCipherFormat) -> Bool {
        files.fileExists(atPath: fileURL(id, role: role, format: format).path)
    }

    /// Removes one file, treating absence as success.
    func removeIfPresent(_ url: URL) throws {
        do { try files.removeItem(at: url) } catch let error as CocoaError where error.code == .fileNoSuchFile {}
    }

    func write(_ data: Data, to url: URL) throws {
        let pending = url.appendingPathExtension("pending")
        guard files.createFile(atPath: pending.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw ClipboardFailure.storage
        }
        defer { try? files.removeItem(at: pending) }
        let handle = try FileHandle(forWritingTo: pending)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
            try files.moveItem(at: pending, to: url)
        } catch {
            try? handle.close()
            throw error
        }
    }

    func encrypt(_ data: Data, id: UUID, role: ClipboardPayloadRole, format: ClipboardCipherFormat,
                 key: SymmetricKey) throws -> Data {
        guard let result = try AES.GCM.seal(data, using: key, authenticating: format.authenticatedData(id, role: role)).combined else {
            throw ClipboardFailure.storage
        }
        return result
    }

    func decrypt(_ id: UUID, role: ClipboardPayloadRole, format: ClipboardCipherFormat, key: SymmetricKey,
                 maximumBytes: Int) throws -> Data {
        do {
            let url = fileURL(id, role: role, format: format)
            let attributes = try files.attributesOfItem(atPath: url.path)
            guard let size = attributes[.size] as? NSNumber, size.intValue <= maximumBytes,
                  attributes[.type] as? FileAttributeType == .typeRegular else { throw ClipboardFailure.damagedEntry }
            let sealed = try AES.GCM.SealedBox(combined: Data(contentsOf: url))
            return try AES.GCM.open(sealed, using: key, authenticating: format.authenticatedData(id, role: role))
        } catch { throw ClipboardFailure.damagedEntry }
    }
}
