import CryptoKit
import Foundation
import SQLite3
import OSLog

public struct ClipboardLibrary: Sendable {
    public let entries: [ClipboardEntry]
    public let databaseBytes: Int
    /// False when only older history could be read because the current key is unavailable.
    /// New copies cannot be stored until it becomes available.
    public let currentKeyAvailable: Bool
}

public struct ClipboardMutation: Sendable {
    public let inserted: ClipboardEntry?
    public let removed: Set<UUID>
    public let databaseBytes: Int
}

public struct ClipboardRestoredContent: Sendable {
    public let kind: ClipboardKind
    public let data: Data
    public init(kind: ClipboardKind, data: Data) { self.kind = kind; self.data = data }
}

public actor ClipboardRepository {
    public let directory: URL
    private let keys: any ClipboardKeyProviding
    private let sql: ClipboardSQLStore
    private let payloads: ClipboardPayloadStore
    private let files = FileManager.default
    private var memory: ClipboardMemoryCache
    private var memoryAccessAllowed = true
    private var orphanCleanupPending = false
    private let signposter = OSSignposter(subsystem: "dev.macmanager.MacManager", category: "clipboard-search")
    var cachedBytes: Int { memory.bytes }

    public func setMemoryAccessAllowed(_ allowed: Bool) {
        memoryAccessAllowed = allowed
        if !allowed { memory.clear() }
    }

    private struct Preview: Codable {
        let version: Int
        let text: String?
        let hasCompleteText: Bool?
        let thumbnail: Data?
        let sourceBundleID: String?
        let sourceIsEstimated: Bool
    }

    /// Lazily resolved keys for one repository operation. Failures are cached too, so one
    /// operation never repeats an unavailable Keychain or Secure Enclave request.
    private struct KeyRing {
        let provider: any ClipboardKeyProviding
        var currentResult: Result<SymmetricKey, Error>?
        var legacyResult: Result<SymmetricKey, Error>?
        init(_ provider: any ClipboardKeyProviding, current: SymmetricKey? = nil, legacy: SymmetricKey? = nil) {
            self.provider = provider
            currentResult = current.map { .success($0) }
            legacyResult = legacy.map { .success($0) }
        }
        mutating func current() throws -> SymmetricKey {
            if currentResult == nil { currentResult = Result { try provider.key(createIfMissing: false) } }
            return try currentResult!.get()
        }
        mutating func legacy() throws -> SymmetricKey {
            if legacyResult == nil { legacyResult = Result { try provider.legacyKey() } }
            return try legacyResult!.get()
        }
        mutating func key(for format: ClipboardCipherFormat) throws -> SymmetricKey {
            switch format {
            case .v1: try legacy()
            case .v2: try current()
            }
        }
    }

    public init(directory: URL, keys: any ClipboardKeyProviding, memoryLimitBytes: Int = 16_000_000) {
        self.directory = directory; self.keys = keys
        sql = ClipboardSQLStore(directory: directory)
        payloads = ClipboardPayloadStore(directory: directory)
        memory = ClipboardMemoryCache(limit: max(0, min(16_000_000, memoryLimitBytes)))
    }

    /// Prunes history before loading previews and reuses loaded previews for matching records.
    /// Re-encrypts v1 records with the current key and retires each v1 copy once its v2 copy
    /// verifies again. Returns unreadable previews as damaged entries.
    public func load(preferences: ClipboardPreferences, now: Date, reusing existing: [ClipboardEntry] = []) throws -> ClipboardLibrary {
        guard memoryAccessAllowed else { throw CancellationError() }
        try Task.checkCancellation()
        try open()
        var stored = try sql.storedRecords()
        let hasLegacy = stored.contains { $0.format == .v1 }
        let legacyOnly = hasLegacy && !stored.contains { $0.format == .v2 }
        let current: SymmetricKey?
        do {
            current = try currentKey(stored)
        } catch {
            // Older history stays readable without the current key. Records already in v2
            // need it, and a store with no v1 records has nothing else to show.
            guard legacyOnly else { throw error }
            current = nil
        }
        // A store with only v1 records shows nothing without the legacy key, so it is required.
        // In a mixed store it is resolved only when a v1 record needs it. Without it, migration
        // is skipped and v1 records are listed as damaged while v2 records stay readable.
        var ring = KeyRing(keys, current: current)
        if legacyOnly { _ = try ring.legacy() }
        try Task.checkCancellation()
        try prune(preferences: preferences, now: now)
        stored = try sql.storedRecords()
        cleanOrphans()
        if let current {
            try migrateLegacy(stored, ring: &ring, current: current, now: now)
            stored = try sql.storedRecords()
            try retireLegacy(stored, current: current)
            stored = try sql.storedRecords()
        }
        let reusable = Dictionary(existing.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let entries = try stored.map { item -> ClipboardEntry in
            try Task.checkCancellation()
            let record = item.record
            if let entry = reusable[record.id], entry.record == record, !entry.damaged {
                return ClipboardEntry(record: record, text: compactText(entry.text),
                                      sourceBundleID: entry.sourceBundleID, hasCompleteText: entry.hasCompleteText)
            }
            do {
                let preview = try decodePreview(read(item, role: .preview, maximumBytes: 7_000_000, ring: &ring))
                return ClipboardEntry(record: record, text: compactText(preview.text),
                                      sourceBundleID: preview.sourceBundleID, hasCompleteText: preview.hasCompleteText == true)
            } catch {
                return ClipboardEntry(record: record, text: nil, sourceBundleID: nil, damaged: true)
            }
        }
        return ClipboardLibrary(entries: entries, databaseBytes: databaseBytes, currentKeyAvailable: current != nil)
    }

    private func decodePreview(_ data: Data) throws -> Preview {
        let preview = try JSONDecoder().decode(Preview.self, from: data)
        guard preview.version == 1 || preview.version == 2 else { throw ClipboardFailure.damagedEntry }
        return preview
    }

    /// Reads one ciphertext in the record's authoritative format. A migrated record whose v1
    /// copy was kept because its v2 copy failed verification falls back to that authenticated
    /// v1 copy.
    private func read(_ item: ClipboardStoredRecord, role: ClipboardPayloadRole, maximumBytes: Int,
                      ring: inout KeyRing) throws -> Data {
        let id = item.record.id
        do {
            return try payloads.decrypt(id, role: role, format: item.format, key: ring.key(for: item.format),
                                        maximumBytes: maximumBytes)
        } catch ClipboardFailure.damagedEntry where item.format == .v2 && item.migratedAt != nil
                    && payloads.exists(id, role: role, format: .v1) {
            return try payloads.decrypt(id, role: role, format: .v1, key: ring.legacy(), maximumBytes: maximumBytes)
        }
    }

    /// Migrates v1 records one at a time. Each record is decrypted with the legacy key,
    /// re-encrypted to separate v2 files, read back and compared, and only then switched in
    /// SQLite. An interruption at any point leaves either the untouched v1 row or a verified v2
    /// row; v1 files are never modified here. Damaged originals stay as they are.
    private func migrateLegacy(_ stored: [ClipboardStoredRecord], ring: inout KeyRing, current: SymmetricKey,
                               now: Date) throws {
        let legacy = stored.filter { $0.format == .v1 }
        guard !legacy.isEmpty, let legacyKey = try? ring.legacy() else { return }
        for item in legacy {
            try Task.checkCancellation()
            let id = item.record.id
            guard let payload = try? payloads.decrypt(id, role: .payload, format: .v1, key: legacyKey, maximumBytes: 21_000_000),
                  let preview = try? payloads.decrypt(id, role: .preview, format: .v1, key: legacyKey, maximumBytes: 7_000_000) else {
                // A missing or damaged original is left in place and shown as before.
                continue
            }
            let plaintext: [(ClipboardPayloadRole, Data)] = [(.payload, payload), (.preview, preview)]
            do {
                // A v1 row's v2 files are leftovers of an interrupted attempt, never authoritative.
                try removeFiles(id, format: .v2)
                for (role, data) in plaintext {
                    let sealed = try payloads.encrypt(data, id: id, role: role, format: .v2, key: current)
                    try payloads.write(sealed, to: payloads.fileURL(id, role: role, format: .v2))
                }
                for (role, data) in plaintext {
                    let maximum = role == .payload ? 21_000_000 : 7_000_000
                    guard try payloads.decrypt(id, role: role, format: .v2, key: current, maximumBytes: maximum) == data else {
                        throw ClipboardFailure.storage
                    }
                }
                // The renamed v2 files must survive power loss before SQLite points at them and
                // before retirement can remove the v1 originals.
                try payloads.synchronizeDirectory()
                try Task.checkCancellation()
                guard try sql.markMigrated(id, at: now) else { throw ClipboardFailure.storage }
            } catch {
                try? removeFiles(id, format: .v2)
                if error is CancellationError { throw error }
                // Typically out of space. Keep the v1 record and resume on a later load.
                MacManagerLog.clipboard.error("Clipboard re-encryption deferred")
                return
            }
        }
    }

    /// Removes the v1 files of migrated records once both v2 copies open again with the current
    /// key. Older builds cannot open a schema 2 store, so the v1 copies serve no rollback; keeping
    /// them would exceed the storage limit. A record whose v2 copy fails keeps its v1 files and
    /// stays marked, so it is retried on every load and never loses its only readable copy.
    private func retireLegacy(_ stored: [ClipboardStoredRecord], current: SymmetricKey) throws {
        for item in stored where item.format == .v2 && item.migratedAt != nil {
            try Task.checkCancellation()
            let id = item.record.id
            guard (try? payloads.decrypt(id, role: .payload, format: .v2, key: current, maximumBytes: 21_000_000)) != nil,
                  (try? payloads.decrypt(id, role: .preview, format: .v2, key: current, maximumBytes: 7_000_000)) != nil else {
                MacManagerLog.clipboard.error("Clipboard legacy copy retained")
                continue
            }
            do {
                // Clearing the mark last means an interruption only repeats this step.
                try removeFiles(id, format: .v1)
                try sql.clearMigrated(id)
            } catch {
                MacManagerLog.clipboard.error("Clipboard legacy retirement deferred")
            }
        }
    }

    private func removeFiles(_ id: UUID, format: ClipboardCipherFormat) throws {
        for role in ClipboardPayloadRole.allCases {
            try payloads.removeIfPresent(payloads.fileURL(id, role: role, format: format))
        }
    }

    /// Encrypts and stores a new copy unless it duplicates the latest payload. The returned
    /// mutation includes retention removals even when the copy is a duplicate. Entries in
    /// `removing` leave with the insertion, before retention could evict others in their place.
    @discardableResult
    public func insert(_ content: ClipboardContent, preferences: ClipboardPreferences, now: Date,
                       removing: Set<UUID> = []) throws -> ClipboardMutation {
        guard memoryAccessAllowed else { throw CancellationError() }
        try Task.checkCancellation()
        guard content.isValid, preferences.isValid else { throw ClipboardFailure.tooLarge }
        try open()
        let key = try currentKey(sql.storedRecords())
        try Task.checkCancellation()
        var removed = try prune(preferences: preferences, now: now)
        var ring = KeyRing(keys, current: key)
        if let latest = try sql.storedRecords(limit: 1).first, latest.record.kind == content.kind,
           let previous = try? read(latest, role: .payload, maximumBytes: 21_000_000, ring: &ring),
           previous == content.data {
            return ClipboardMutation(inserted: nil, removed: removed, databaseBytes: databaseBytes)
        }
        let id = UUID()
        let text = content.kind == .text ? String(data: content.data, encoding: .utf8) : nil
        let hasCompleteText = text.map { $0.utf8.count <= 1_200 && $0.count <= 300 } ?? false
        let preview = Preview(version: 2, text: compactText(text), hasCompleteText: hasCompleteText,
                              thumbnail: content.thumbnail, sourceBundleID: content.sourceBundleID,
                              sourceIsEstimated: content.sourceIsEstimated)
        let payload = try payloads.encrypt(content.data, id: id, role: .payload, format: .v2, key: key)
        let previewData = try payloads.encrypt(JSONEncoder().encode(preview), id: id, role: .preview, format: .v2, key: key)
        let bytes = payload.count + previewData.count
        guard bytes <= preferences.maximumBytes else { throw ClipboardFailure.tooLarge }
        do {
            // The write lock covers the files too, so that another process cannot remove them as
            // orphans before their row is committed.
            try sql.transaction {
                try Task.checkCancellation()
                try payloads.write(payload, to: payloads.fileURL(id, role: .payload, format: .v2))
                try payloads.write(previewData, to: payloads.fileURL(id, role: .preview, format: .v2))
                try payloads.synchronizeDirectory()
                try Task.checkCancellation()
                let statement = try sql.statement("INSERT INTO entries(id, kind, captured, bytes, format) VALUES (?, ?, ?, ?, 2)")
                defer { sqlite3_finalize(statement) }
                sql.bind(id.uuidString, to: statement, at: 1)
                sql.bind(content.kind.rawValue, to: statement, at: 2)
                sqlite3_bind_double(statement, 3, now.timeIntervalSince1970)
                sqlite3_bind_int64(statement, 4, Int64(bytes))
                guard sqlite3_step(statement) == SQLITE_DONE else { throw ClipboardFailure.storage }
            }
        } catch {
            try? removeFiles(id, format: .v2)
            if error is CancellationError { throw error }
            throw ClipboardFailure.storage
        }
        try remove(removing)
        removed.formUnion(removing)
        removed.formUnion(try prune(preferences: preferences, now: now))
        let record = ClipboardRecord(id: id, kind: content.kind, capturedAt: now, storedBytes: bytes)
        let entry = ClipboardEntry(record: record, text: compactText(preview.text),
                                   sourceBundleID: preview.sourceBundleID, hasCompleteText: preview.hasCompleteText == true)
        return ClipboardMutation(inserted: removed.contains(id) ? nil : entry, removed: removed, databaseBytes: databaseBytes)
    }

    private func compactText(_ text: String?) -> String? {
        text.map { String(String(decoding: $0.utf8.prefix(1_200), as: UTF8.self).prefix(300)) }
    }

    /// Applies retention before reading the payload and caches it only after validation.
    public func restore(_ id: UUID, preferences: ClipboardPreferences, now: Date) throws -> ClipboardRestoredContent {
        guard memoryAccessAllowed else { throw CancellationError() }
        try Task.checkCancellation()
        try open()
        try prune(preferences: preferences, now: now)
        guard let item = try sql.storedRecords(id: id).first else { throw ClipboardFailure.damagedEntry }
        let record = item.record
        // Confirm key access before every restore, including cached payloads.
        var ring = KeyRing(keys)
        _ = try ring.key(for: item.format)
        try Task.checkCancellation()
        let cacheKey = ClipboardMemoryCache.Key(id: id, role: "payload")
        let data = try memory.value(for: cacheKey) ?? read(item, role: .payload, maximumBytes: 21_000_000, ring: &ring)
        guard ClipboardContent(kind: record.kind, data: data).isValid else { throw ClipboardFailure.damagedEntry }
        try Task.checkCancellation()
        memory.insert(data, for: cacheKey)
        return ClipboardRestoredContent(kind: record.kind, data: data)
    }

    public func thumbnail(_ id: UUID) throws -> Data? {
        guard memoryAccessAllowed else { throw CancellationError() }
        try Task.checkCancellation()
        try open()
        guard let item = try sql.storedRecords(id: id).first, item.record.kind == .image else { return nil }
        let cacheKey = ClipboardMemoryCache.Key(id: id, role: "thumbnail")
        if let cached = memory.value(for: cacheKey) { return cached }
        var ring = KeyRing(keys)
        let preview = try decodePreview(read(item, role: .preview, maximumBytes: 7_000_000, ring: &ring))
        guard (preview.thumbnail?.count ?? 0) <= 1_000_000 else {
            throw ClipboardFailure.damagedEntry
        }
        try Task.checkCancellation()
        if let thumbnail = preview.thumbnail { memory.insert(thumbnail, for: cacheKey) }
        return preview.thumbnail
    }

    /// Filters supplied previews against retained records. An empty query reuses loaded previews
    /// without deriving a key, while a text query searches the full text payload.
    public func search(_ query: String, entries: [ClipboardEntry], preferences: ClipboardPreferences,
                       now: Date, limit: Int) throws -> [ClipboardEntry] {
        guard memoryAccessAllowed else { throw CancellationError() }
        try Task.checkCancellation()
        let interval = signposter.beginInterval("Filter", id: signposter.makeSignpostID())
        defer { signposter.endInterval("Filter", interval) }
        guard limit > 0 else { return [] }
        try open()
        let stored = try sql.storedRecords()
        let live = Set(ClipboardRetention.retained(stored.map(\.record), preferences: preferences, now: now).map(\.id))
        if query.isEmpty {
            // These previews are already decrypted. Listing them requires no hardware key operation.
            let result = Array(entries.lazy.filter { live.contains($0.id) && !$0.damaged }.prefix(limit))
            try Task.checkCancellation()
            return result
        }
        let items = Dictionary(stored.map { ($0.record.id, $0) }, uniquingKeysWith: { first, _ in first })
        var ring = KeyRing(keys)
        var result: [ClipboardEntry] = []
        for entry in entries where live.contains(entry.id) && !entry.damaged {
            try Task.checkCancellation()
            if entry.record.kind == .text {
                // Complete previews can rule out matches. Verify positives against the
                // payload so missing or corrupt payloads still stay out of search results.
                if entry.hasCompleteText, entry.text?.localizedStandardContains(query) == false { continue }
                guard let item = items[entry.id] else { continue }
                // Key failures end the search; a damaged entry is only skipped.
                _ = try ring.key(for: item.format)
                // Do not fill the cache with the entire history during a scan.
                do {
                    let cacheKey = ClipboardMemoryCache.Key(id: entry.id, role: "payload")
                    let data = try memory.value(for: cacheKey) ?? read(item, role: .payload, maximumBytes: 1_000_100, ring: &ring)
                    if let text = String(data: data, encoding: .utf8), text.localizedStandardContains(query) { result.append(entry) }
                } catch { if error is CancellationError { throw error } }
            }
            if result.count == limit { break }
        }
        try Task.checkCancellation()
        return result
    }

    public func delete(_ ids: Set<UUID>) throws {
        try open()
        try remove(ids)
    }

    public func clear() throws {
        memory.clear()
        sql.close()
        if files.fileExists(atPath: directory.path) { try files.removeItem(at: directory) }
        orphanCleanupPending = false
    }

    // Metadata retention can run during pause or session lock without decrypting content.
    @discardableResult
    public func maintain(preferences: ClipboardPreferences, now: Date) throws -> Set<UUID> {
        try open()
        let removed = try prune(preferences: preferences, now: now)
        if orphanCleanupPending { cleanOrphans() }
        return removed
    }

    /// Returns the age-limit deadline for the oldest record, or nil for empty history.
    /// Rejects invalid timestamps so maintenance never schedules work using a coerced value.
    public func nextExpiration(preferences: ClipboardPreferences) throws -> Date? {
        try open()
        if orphanCleanupPending { return .distantPast }
        let query = try sql.statement("SELECT captured FROM entries ORDER BY captured ASC LIMIT 1")
        defer { sqlite3_finalize(query) }
        let result = sqlite3_step(query)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW,
              [SQLITE_INTEGER, SQLITE_FLOAT].contains(sqlite3_column_type(query, 0)) else { throw ClipboardFailure.storage }
        let captured = sqlite3_column_double(query, 0)
        guard captured.isFinite else { throw ClipboardFailure.storage }
        return Date(timeIntervalSince1970: captured + Double(preferences.maximumDays) * 86_400)
    }

    public func removalCount(preferences: ClipboardPreferences, now: Date) throws -> Int {
        try open()
        let all = try sql.records()
        return all.count - ClipboardRetention.retained(all, preferences: preferences, now: now).count
    }

    private var databaseBytes: Int { sql.databaseBytes }
    private func open() throws { try sql.open() }
    /// Returns the key for new writes. It may be created only while no v2 record and no v2
    /// ciphertext exist; otherwise a missing or inaccessible key is an error, never a reason to
    /// replace it. A v1 key is never created.
    private func currentKey(_ stored: [ClipboardStoredRecord]) throws -> SymmetricKey {
        // v2 files named for a record that is still v1 are leftovers of an interrupted
        // migration. That record's v1 copy is authoritative and its v2 files are replaced
        // before it switches, so they never protect a key. Any other v2 file does.
        let staging = Set(stored.filter { $0.format == .v1 }.map(\.record.id))
        let hasCurrent = try stored.contains { $0.format == .v2 } || payloads.containsCurrentFormatFiles(excluding: staging)
        return try keys.key(createIfMissing: !hasCurrent)
    }

    @discardableResult
    private func prune(preferences: ClipboardPreferences, now: Date) throws -> Set<UUID> {
        guard preferences.isValid else { throw ClipboardFailure.storage }
        let all = try sql.records()
        let retained = Set(ClipboardRetention.retained(all, preferences: preferences, now: now).map(\.id))
        let removed = Set(all.map(\.id)).subtracting(retained)
        try remove(removed)
        return removed
    }

    /// Reads the records under the write lock. An insert in another process is then either
    /// committed and visible, or has not written its files yet.
    private func cleanOrphans() {
        do {
            try sql.transaction { try payloads.removeOrphans(records: sql.records()) }
            orphanCleanupPending = false
        } catch {
            orphanCleanupPending = true
            MacManagerLog.clipboard.error("Clipboard orphan cleanup deferred")
        }
    }

    private func remove(_ ids: Set<UUID>) throws {
        guard !ids.isEmpty else { return }
        memory.remove(ids)
        try sql.execute("BEGIN IMMEDIATE")
        do {
            for id in ids {
                let query = try sql.statement("DELETE FROM entries WHERE id = ?")
                sql.bind(id.uuidString, to: query, at: 1)
                let result = sqlite3_step(query)
                sqlite3_finalize(query)
                guard result == SQLITE_DONE else { throw ClipboardFailure.storage }
            }
            try sql.execute("COMMIT")
        } catch {
            try? sql.execute("ROLLBACK")
            throw ClipboardFailure.storage
        }
        for id in ids {
            for format in ClipboardCipherFormat.allCases {
                do {
                    try removeFiles(id, format: format)
                } catch {
                    orphanCleanupPending = true
                    MacManagerLog.clipboard.error("Clipboard file cleanup deferred")
                }
            }
        }
    }

}
