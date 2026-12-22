import CryptoKit
import Foundation
import LocalAuthentication
import Security
import SQLite3
import Synchronization
import Testing
@testable import MacManagerCore

// Synthetic fixtures only: temporary directories, in-memory keys, a fake SecItem backend and a
// software KEM stand-in. Nothing here reads or writes a real Keychain item, creates a Secure
// Enclave key or touches real clipboard history.

private final class MigrationKeys: ClipboardKeyProviding {
    struct State {
        var currentAvailable = true
        /// The current key does not exist yet; a request that permits creation creates it.
        var currentMissing = false
        var legacyAvailable = true
        var createRequests: [Bool] = []
        var legacyReads = 0
    }
    let current = SymmetricKey(size: .bits256)
    let legacy: SymmetricKey
    let state = Mutex(State())
    init(legacy: SymmetricKey) { self.legacy = legacy }

    func key(createIfMissing: Bool) throws -> SymmetricKey {
        let available = state.withLock { state in
            state.createRequests.append(createIfMissing)
            if state.currentMissing && createIfMissing { state.currentMissing = false; state.currentAvailable = true }
            return state.currentAvailable && !state.currentMissing
        }
        guard available else { throw ClipboardFailure.keyUnavailable }
        return current
    }
    func legacyKey() throws -> SymmetricKey {
        let available = state.withLock { state in
            state.legacyReads += 1
            return state.legacyAvailable
        }
        guard available else { throw ClipboardFailure.keyUnavailable }
        return legacy
    }
    func set(current: Bool? = nil, legacy: Bool? = nil) {
        state.withLock { state in
            if let current { state.currentAvailable = current }
            if let legacy { state.legacyAvailable = legacy }
        }
    }
}

/// Writes a store exactly as a build before the v2 key did: the original table without the
/// format columns, v1 file names and v1 authenticated data.
private struct LegacyStore {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("MacManagerCoreClipboardMigration-\(UUID().uuidString)")
    let key = SymmetricKey(size: .bits256)
    var payloads: ClipboardPayloadStore { ClipboardPayloadStore(directory: directory) }

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try execute("""
            CREATE TABLE entries (id TEXT PRIMARY KEY NOT NULL, kind TEXT NOT NULL, captured REAL NOT NULL, bytes INTEGER NOT NULL);
            CREATE INDEX entries_captured ON entries(captured DESC, id ASC);
            PRAGMA user_version=1;
            """)
    }

    func execute(_ sql: String) throws {
        var handle: OpaquePointer?
        guard sqlite3_open(directory.appendingPathComponent("history.sqlite").path, &handle) == SQLITE_OK else {
            sqlite3_close(handle); throw ClipboardFailure.storage
        }
        defer { sqlite3_close(handle) }
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw ClipboardFailure.storage }
    }

    @discardableResult
    func add(_ text: String, at date: Date) throws -> UUID {
        let id = UUID()
        let preview = try JSONSerialization.data(withJSONObject: [
            "version": 2, "text": text, "hasCompleteText": true, "sourceIsEstimated": false
        ] as [String: Any])
        var bytes = 0
        for (role, data) in [(ClipboardPayloadRole.payload, Data(text.utf8)), (.preview, preview)] {
            let sealed = try payloads.encrypt(data, id: id, role: role, format: .v1, key: key)
            try payloads.write(sealed, to: payloads.fileURL(id, role: role, format: .v1))
            bytes += sealed.count
        }
        // The pre-v2 INSERT names no format column, exactly as an older build wrote rows.
        try execute("INSERT INTO entries(id, kind, captured, bytes) VALUES ('\(id.uuidString)', 'text', \(date.timeIntervalSince1970), \(bytes))")
        return id
    }

    func userVersion() throws -> Int32 {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(directory.appendingPathComponent("history.sqlite").path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(handle); throw ClipboardFailure.storage
        }
        defer { sqlite3_close(handle) }
        var query: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "PRAGMA user_version", -1, &query, nil) == SQLITE_OK else { throw ClipboardFailure.storage }
        defer { sqlite3_finalize(query) }
        guard sqlite3_step(query) == SQLITE_ROW else { throw ClipboardFailure.storage }
        return sqlite3_column_int(query, 0)
    }

    func columns() throws -> Set<String> {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(directory.appendingPathComponent("history.sqlite").path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(handle); throw ClipboardFailure.storage
        }
        defer { sqlite3_close(handle) }
        var query: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "PRAGMA table_info(entries)", -1, &query, nil) == SQLITE_OK else { throw ClipboardFailure.storage }
        defer { sqlite3_finalize(query) }
        var names: Set<String> = []
        while sqlite3_step(query) == SQLITE_ROW { names.insert(String(cString: sqlite3_column_text(query, 1))) }
        return names
    }

    func stored() throws -> [UUID: ClipboardStoredRecord] {
        let sql = ClipboardSQLStore(directory: directory)
        try sql.open()
        defer { sql.close() }
        return Dictionary(uniqueKeysWithValues: try sql.storedRecords().map { ($0.record.id, $0) })
    }

    /// Contents of every managed ciphertext file, keyed by name.
    func ciphertexts() throws -> [String: Data] {
        var result: [String: Data] = [:]
        for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        where ClipboardPayloadStore.managedExtensions.contains(url.pathExtension) {
            result[url.lastPathComponent] = try Data(contentsOf: url)
        }
        return result
    }

    func v1Files(_ id: UUID) throws -> [String: Data] {
        let names = Set(ClipboardPayloadRole.allCases.map { "\(id.uuidString).\(ClipboardCipherFormat.v1.fileExtension($0))" })
        return try ciphertexts().filter { names.contains($0.key) }
    }
    func exists(_ id: UUID, _ role: ClipboardPayloadRole, _ format: ClipboardCipherFormat) -> Bool {
        payloads.exists(id, role: role, format: format)
    }
}

private func text(_ content: ClipboardRestoredContent) -> String? { String(data: content.data, encoding: .utf8) }

@Test func clipboardMigrationReencryptsMixedHistoryAndRetiresVerifiedLegacyCopies() async throws {
    let store = try LegacyStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let now = Date(timeIntervalSince1970: 1_000_000)
    let first = try store.add("legacy one", at: now.addingTimeInterval(-2))
    let second = try store.add("legacy two", at: now.addingTimeInterval(-1))
    let keys = MigrationKeys(legacy: store.key)
    let repository = ClipboardRepository(directory: store.directory, keys: keys)
    var settings = ClipboardPreferences(); settings.maximumDays = 30

    // A new copy in a store with only v1 history may create the v2 key; it is written as v2.
    let inserted = try #require(try await repository.insert(ClipboardContent(kind: .text, data: Data("new v2".utf8)),
                                                            preferences: settings, now: now).inserted)
    #expect(keys.state.withLock { $0.createRequests } == [true])
    #expect(try store.stored()[inserted.id]?.format == .v2)
    #expect(!store.exists(inserted.id, .payload, .v1))
    // The insert alone upgraded the schema, so older builds can no longer open the store.
    #expect(try store.userVersion() == 2)

    let library = try await repository.load(preferences: settings, now: now)
    #expect(library.currentKeyAvailable)
    #expect(library.entries.map(\.text) == ["new v2", "legacy two", "legacy one"])
    #expect(library.entries.allSatisfy { !$0.damaged })
    // Once v2 records exist the key is never created again.
    #expect(keys.state.withLock { $0.createRequests.dropFirst().allSatisfy { !$0 } })
    let stored = try store.stored()
    for id in [first, second] {
        #expect(stored[id]?.format == .v2)
        // The v2 copy verified again, so its v1 files were retired in the same load.
        #expect(stored[id]?.migratedAt == nil)
        for role in ClipboardPayloadRole.allCases {
            #expect(store.exists(id, role, .v2) && !store.exists(id, role, .v1))
            // v2 ciphertext is bound to the new key and to its own authenticated context.
            #expect(throws: ClipboardFailure.damagedEntry) {
                try store.payloads.decrypt(id, role: role, format: .v2, key: store.key, maximumBytes: 1_000_000)
            }
        }
    }
    #expect(text(try await repository.restore(first, preferences: settings, now: now)) == "legacy one")
    let reopened = try await ClipboardRepository(directory: store.directory, keys: keys)
        .restore(second, preferences: settings, now: now)
    #expect(text(reopened) == "legacy two")
    // Only one ciphertext generation remains on disk, so the storage limit still holds.
    #expect(try store.ciphertexts().keys.allSatisfy { $0.hasSuffix("2") })
}

@Test func clipboardInterruptedMigrationResumesFromUntouchedOriginals() async throws {
    let store = try LegacyStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let now = Date(timeIntervalSince1970: 1_000_000)
    let id = try store.add("interrupted", at: now)
    let originals = try store.v1Files(id)
    // A crash after writing one v2 file and while writing the other, before the SQLite switch.
    try Data("stale".utf8).write(to: store.payloads.fileURL(id, role: .payload, format: .v2))
    try Data("partial".utf8).write(to: store.payloads.fileURL(id, role: .preview, format: .v2).appendingPathExtension("pending"))
    let keys = MigrationKeys(legacy: store.key)
    let repository = ClipboardRepository(directory: store.directory, keys: keys)

    // Migration runs only inside a permitted load; a locked session does no key or file work.
    await repository.setMemoryAccessAllowed(false)
    await #expect(throws: CancellationError.self) { try await repository.load(preferences: .init(), now: now) }
    #expect(keys.state.withLock { $0.createRequests.isEmpty && $0.legacyReads == 0 })
    #expect(try store.v1Files(id) == originals)
    await repository.setMemoryAccessAllowed(true)

    // Leftover v2 files of a v1 row are not authoritative, so they do not protect a key...
    let resumed = try await repository.load(preferences: .init(), now: now)
    #expect(keys.state.withLock { $0.createRequests } == [true])
    #expect(resumed.entries.first?.text == "interrupted")
    // ...and are replaced by a verified copy before the row switches. The originals are
    // removed only after the switch and a second verification.
    #expect(try store.stored()[id]?.format == .v2)
    #expect(try store.stored()[id]?.migratedAt == nil)
    #expect(try store.v1Files(id).isEmpty)
    #expect(!FileManager.default.fileExists(atPath: store.payloads.fileURL(id, role: .preview, format: .v2)
        .appendingPathExtension("pending").path))
    #expect(text(try await repository.restore(id, preferences: .init(), now: now)) == "interrupted")
}

@Test func clipboardLegacyKeyUnavailablePreservesHistoryAndRecovers() async throws {
    let store = try LegacyStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let now = Date(timeIntervalSince1970: 1_000_000)
    let id = try store.add("needs legacy key", at: now)
    let before = try store.ciphertexts()
    let keys = MigrationKeys(legacy: store.key)
    keys.set(legacy: false)
    let repository = ClipboardRepository(directory: store.directory, keys: keys)

    await #expect(throws: ClipboardFailure.keyUnavailable) { try await repository.load(preferences: .init(), now: now) }
    await #expect(throws: ClipboardFailure.keyUnavailable) { try await repository.restore(id, preferences: .init(), now: now) }
    #expect(try store.ciphertexts() == before)
    #expect(try store.stored()[id]?.format == .v1)

    keys.set(legacy: true)
    let library = try await repository.load(preferences: .init(), now: now)
    #expect(library.entries.map(\.text) == ["needs legacy key"])
    #expect(try store.stored()[id]?.format == .v2)
}

@MainActor @Test func clipboardCurrentKeyUnavailableKeepsLegacyHistoryReadOnlyAndBlocksCapture() async throws {
    let store = try LegacyStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let now = Date(timeIntervalSince1970: 1_000_000)
    let id = try store.add("read only", at: now)
    let before = try store.ciphertexts()
    let keys = MigrationKeys(legacy: store.key)
    keys.set(current: false)
    let repository = ClipboardRepository(directory: store.directory, keys: keys)

    let library = try await repository.load(preferences: .init(), now: now)
    #expect(!library.currentKeyAvailable)
    #expect(library.entries.map(\.text) == ["read only"])
    #expect(text(try await repository.restore(id, preferences: .init(), now: now)) == "read only")
    await #expect(throws: ClipboardFailure.keyUnavailable) {
        try await repository.insert(ClipboardContent(kind: .text, data: Data("new".utf8)), preferences: .init(), now: now)
    }
    #expect(try store.ciphertexts() == before)
    #expect(try store.stored()[id]?.format == .v1)

    // The service shows the history but keeps capture stopped and retries slowly.
    let pasteboard = MigrationPasteboard()
    var settings = ClipboardPreferences(); settings.enabled = true
    let service = ClipboardService(preferences: settings, pasteboard: pasteboard, repository: repository,
                                   storageExists: true, now: { now })
    await service.start()
    defer { service.stop() }
    #expect(service.entries.map(\.text) == ["read only"])
    #expect(service.failure == .keyUnavailable && service.pollingSeconds == 5)
    pasteboard.changeCount += 1
    service.poll()
    #expect(pasteboard.captures == 0)
    // Restoring older history needs only the legacy key. It does not prove the current key is
    // available, so capture stays stopped and the slow retry continues.
    #expect(await service.restore(id))
    #expect(service.failure == .keyUnavailable && service.pollingSeconds == 5 && service.status == .unavailable)
    pasteboard.changeCount += 1
    service.poll()
    #expect(pasteboard.captures == 0)

    keys.set(current: true)
    await service.retryCaptureStorage()
    #expect(service.failure == nil)
    #expect(try store.stored()[id]?.format == .v2)

    // With v2 records present, a missing current key is never treated as read-only history.
    keys.set(current: false)
    await #expect(throws: ClipboardFailure.keyUnavailable) { try await repository.load(preferences: .init(), now: now) }
    #expect(keys.state.withLock { $0.createRequests.last } == false)
}

@Test func clipboardUnverifiedV2CopyKeepsItsLegacyFallback() async throws {
    let store = try LegacyStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let now = Date(timeIntervalSince1970: 1_000_000)
    let damaged = try store.add("fallback", at: now.addingTimeInterval(-1))
    let healthy = try store.add("retired", at: now)
    let originals = try store.v1Files(damaged)
    let keys = MigrationKeys(legacy: store.key)
    let repository = ClipboardRepository(directory: store.directory, keys: keys)
    var settings = ClipboardPreferences(); settings.maximumDays = 30
    _ = try await repository.load(preferences: settings, now: now)
    #expect(!store.exists(damaged, .payload, .v1))

    // State after a crash between the SQLite switch and retirement, with a v2 copy that was
    // damaged afterwards: the row is v2 and still marked, and the v1 originals remain.
    for (name, data) in originals { try data.write(to: store.directory.appendingPathComponent(name)) }
    try store.execute("UPDATE entries SET migrated = \(now.timeIntervalSince1970) WHERE id = '\(damaged.uuidString)'")
    try Data("broken".utf8).write(to: store.payloads.fileURL(damaged, role: .payload, format: .v2))
    let fresh = ClipboardRepository(directory: store.directory, keys: keys)
    #expect(text(try await fresh.restore(damaged, preferences: settings, now: now)) == "fallback")

    let library = try await fresh.load(preferences: settings, now: now.addingTimeInterval(60))
    #expect(library.entries.allSatisfy { !$0.damaged })
    // A v2 copy that no longer verifies is never retired against its only good original.
    #expect(try store.stored()[damaged]?.migratedAt == now)
    #expect(try store.v1Files(damaged) == originals)
    #expect(text(try await fresh.restore(damaged, preferences: settings, now: now)) == "fallback")
    // A retired record has nothing to fall back to.
    #expect(!store.exists(healthy, .payload, .v1))
    try Data("broken".utf8).write(to: store.payloads.fileURL(healthy, role: .payload, format: .v2))
    await #expect(throws: ClipboardFailure.damagedEntry) {
        try await ClipboardRepository(directory: store.directory, keys: keys).restore(healthy, preferences: settings, now: now)
    }
}

@Test func clipboardDamagedOrMissingOriginalsAreNeverDiscarded() async throws {
    let store = try LegacyStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let now = Date(timeIntervalSince1970: 1_000_000)
    let good = try store.add("good", at: now)
    let corrupt = try store.add("corrupt", at: now.addingTimeInterval(-1))
    let missing = try store.add("missing", at: now.addingTimeInterval(-2))
    try Data("garbage".utf8).write(to: store.payloads.fileURL(corrupt, role: .payload, format: .v1))
    try FileManager.default.removeItem(at: store.payloads.fileURL(missing, role: .preview, format: .v1))
    let corruptFiles = try store.v1Files(corrupt), missingFiles = try store.v1Files(missing)
    let repository = ClipboardRepository(directory: store.directory, keys: MigrationKeys(legacy: store.key))

    let library = try await repository.load(preferences: .init(), now: now)
    #expect(library.entries.count == 3)
    #expect(library.entries.first { $0.id == missing }?.damaged == true)
    #expect(library.entries.first { $0.id == corrupt }?.text == "corrupt")
    let stored = try store.stored()
    #expect(stored[good]?.format == .v2)
    #expect(stored[corrupt]?.format == .v1 && stored[missing]?.format == .v1)
    #expect(try store.v1Files(corrupt) == corruptFiles && store.v1Files(missing) == missingFiles)
    for id in [corrupt, missing] { #expect(!store.exists(id, .payload, .v2) && !store.exists(id, .preview, .v2)) }
}

@Test func clipboardMigrationWriteFailureKeepsLegacyRecordAndResumes() async throws {
    let store = try LegacyStore()
    defer {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: store.directory.path)
        try? FileManager.default.removeItem(at: store.directory)
    }
    let now = Date(timeIntervalSince1970: 1_000_000)
    let id = try store.add("no space", at: now)
    let before = try store.ciphertexts()
    let keys = MigrationKeys(legacy: store.key)
    let repository = ClipboardRepository(directory: store.directory, keys: keys)
    keys.set(current: false)
    _ = try await repository.load(preferences: .init(), now: now) // Opens the database first.

    // A directory that refuses new files stands in for a full volume.
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: store.directory.path)
    keys.set(current: true)
    let library = try await repository.load(preferences: .init(), now: now)
    #expect(library.entries.map(\.text) == ["no space"])
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: store.directory.path)
    #expect(try store.ciphertexts() == before)
    #expect(try store.stored()[id]?.format == .v1)

    _ = try await repository.load(preferences: .init(), now: now)
    #expect(try store.stored()[id]?.format == .v2)
    #expect(text(try await repository.restore(id, preferences: .init(), now: now)) == "no space")
}

@Test func clipboardSchemaUpgradeLocksOutPreviousBuildsAndKeepsOldRowsReadable() async throws {
    let store = try LegacyStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let now = Date(timeIntervalSince1970: 1_000_000)
    let id = try store.add("written by previous build", at: now)
    #expect(try store.userVersion() == 1)
    let keys = MigrationKeys(legacy: store.key)
    // A locked current key still upgrades the schema and keeps the original row readable.
    keys.set(current: false)
    let readOnly = try await ClipboardRepository(directory: store.directory, keys: keys).load(preferences: .init(), now: now)
    #expect(readOnly.entries.map(\.text) == ["written by previous build"])
    // Builds before schema 2 accept only user_version 0 or 1 and fail with a storage error
    // before reading or pruning anything.
    #expect(try store.userVersion() == 2)
    #expect(try store.columns() == ["id", "kind", "captured", "bytes", "format", "migrated"])
    #expect(try store.stored()[id]?.format == .v1)

    keys.set(current: true)
    let library = try await ClipboardRepository(directory: store.directory, keys: keys).load(preferences: .init(), now: now)
    #expect(library.entries.map(\.text) == ["written by previous build"])
    #expect(try store.stored()[id]?.format == .v2)
}

@Test func clipboardSchemaUpgradeIsAtomicAndRefusesUnknownVersions() async throws {
    let now = Date(timeIntervalSince1970: 1_000_000)
    // A schema 1 table that cannot be upgraded must stay exactly as it was.
    let broken = try LegacyStore()
    defer { try? FileManager.default.removeItem(at: broken.directory) }
    try broken.execute("DROP TABLE entries; CREATE TABLE entries (id TEXT PRIMARY KEY NOT NULL, kind TEXT NOT NULL, captured REAL NOT NULL)")
    let keys = MigrationKeys(legacy: broken.key)
    await #expect(throws: ClipboardFailure.storage) {
        try await ClipboardRepository(directory: broken.directory, keys: keys).load(preferences: .init(), now: now)
    }
    #expect(try broken.userVersion() == 1)
    #expect(try broken.columns() == ["id", "kind", "captured"])

    // A store from a newer build is refused without changes or key requests.
    let newer = try LegacyStore()
    defer { try? FileManager.default.removeItem(at: newer.directory) }
    try newer.add("future", at: now)
    try newer.execute("PRAGMA user_version=3")
    let before = try newer.ciphertexts()
    let newerKeys = MigrationKeys(legacy: newer.key)
    await #expect(throws: ClipboardFailure.storage) {
        try await ClipboardRepository(directory: newer.directory, keys: newerKeys).load(preferences: .init(), now: now)
    }
    #expect(try newer.userVersion() == 3)
    #expect(try newer.columns() == ["id", "kind", "captured", "bytes"])
    #expect(try newer.ciphertexts() == before)
    #expect(newerKeys.state.withLock { $0.createRequests.isEmpty && $0.legacyReads == 0 })
}

@Test func clipboardMissingLegacyKeyKeepsCurrentHistoryVisible() async throws {
    let store = try LegacyStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let now = Date(timeIntervalSince1970: 1_000_000)
    let legacy = try store.add("older", at: now.addingTimeInterval(-1))
    let keys = MigrationKeys(legacy: store.key)
    let repository = ClipboardRepository(directory: store.directory, keys: keys)
    var settings = ClipboardPreferences(); settings.maximumDays = 30
    // A v2 record next to a v1 record that has not been migrated yet.
    let inserted = try #require(try await repository.insert(ClipboardContent(kind: .text, data: Data("newer".utf8)),
                                                            preferences: settings, now: now).inserted)
    let originals = try store.v1Files(legacy)
    keys.set(legacy: false)

    let library = try await repository.load(preferences: settings, now: now)
    #expect(library.currentKeyAvailable)
    #expect(library.entries.first { $0.id == inserted.id }.map { !$0.damaged && $0.text == "newer" } == true)
    // The v1 record cannot be read, so it is listed as damaged and left untouched.
    #expect(library.entries.first { $0.id == legacy }?.damaged == true)
    #expect(try store.stored()[legacy]?.format == .v1)
    #expect(try store.v1Files(legacy) == originals)
    #expect(text(try await repository.restore(inserted.id, preferences: settings, now: now)) == "newer")

    keys.set(legacy: true)
    let recovered = try await repository.load(preferences: settings, now: now, reusing: library.entries)
    #expect(recovered.entries.allSatisfy { !$0.damaged })
    #expect(recovered.entries.map(\.text) == ["newer", "older"])
    #expect(try store.stored()[legacy]?.format == .v2)
}

@Test func clipboardInterruptedMigrationWithoutAKeyCreatesOneAndResumes() async throws {
    let store = try LegacyStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let now = Date(timeIntervalSince1970: 1_000_000)
    let id = try store.add("staged", at: now)
    // Leftovers of an interrupted migration whose v2 key was later lost.
    try Data("stale".utf8).write(to: store.payloads.fileURL(id, role: .payload, format: .v2))
    try Data("partial".utf8).write(to: store.payloads.fileURL(id, role: .preview, format: .v2).appendingPathExtension("pending"))
    let keys = MigrationKeys(legacy: store.key)
    keys.state.withLock { $0.currentMissing = true }

    let library = try await ClipboardRepository(directory: store.directory, keys: keys).load(preferences: .init(), now: now)
    #expect(keys.state.withLock { $0.createRequests } == [true])
    #expect(library.currentKeyAvailable)
    #expect(library.entries.map(\.text) == ["staged"])
    #expect(try store.stored()[id]?.format == .v2)
    #expect(try store.v1Files(id).isEmpty)
}

@Test func clipboardUnattributedCurrentCiphertextStillProtectsAMissingKey() async throws {
    let store = try LegacyStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let now = Date(timeIntervalSince1970: 1_000_000)
    let id = try store.add("kept", at: now)
    // v2 ciphertext that no v1 record owns may belong to a lost key and must keep it protected.
    for name in ["\(UUID().uuidString).payload2", "\(id.uuidString).extra.preview2.pending", "notes.payload2"] {
        try Data("unknown".utf8).write(to: store.directory.appendingPathComponent(name))
        let keys = MigrationKeys(legacy: store.key)
        keys.state.withLock { $0.currentMissing = true }
        let library = try await ClipboardRepository(directory: store.directory, keys: keys).load(preferences: .init(), now: now)
        #expect(keys.state.withLock { $0.createRequests } == [false])
        #expect(!library.currentKeyAvailable && library.entries.map(\.text) == ["kept"])
        #expect(try store.stored()[id]?.format == .v1)
        // Orphan cleanup may already have removed it.
        try? FileManager.default.removeItem(at: store.directory.appendingPathComponent(name))
    }
}

@Test func clipboardDirectorySynchronizationFailsClosed() throws {
    let store = try LegacyStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    try store.payloads.synchronizeDirectory()
    let missing = ClipboardPayloadStore(directory: store.directory.appendingPathComponent("missing"))
    #expect(throws: ClipboardFailure.storage) { try missing.synchronizeDirectory() }
}

@MainActor private final class MigrationPasteboard: ClipboardPasteboard {
    var changeCount = 0
    var access = ClipboardAccess.allowed
    var captures = 0
    func requestAccess() {}
    func capture(exclusions: Set<String>) -> ClipboardCapture {
        captures += 1
        return .content(ClipboardRawContent(kind: .text, data: Data("captured".utf8)))
    }
    func restore(_ content: ClipboardRestoredContent) throws {}
    func copy(_ text: String) {}
}

// MARK: - Keychain item handling with a fake SecItem backend and a software KEM stand-in

/// Records every SecItem call. Only file-based, non-synchronizable queries that state the
/// backend explicitly can match the stored item.
private final class FakeKeychain: ClipboardKeychainBackend {
    struct Added: Sendable {
        let dataProtection: Bool?, synchronizable: Bool, account: String, service: String
        let accessible: String?, value: Data?
    }
    struct State {
        var current: Data?
        var copyStatus: OSStatus?
        var addStatus: OSStatus?
        var winner: Data?
        var added: [Added] = []
        var queriedAccounts: [String] = []
        var dataProtectionReads: [Bool?] = []
        var noninteractiveReads: [Bool] = []
    }
    let state = Mutex(State())

    func copy(_ query: [String: Any]) -> (OSStatus, Data?) {
        let account = query[kSecAttrAccount as String] as? String ?? ""
        let dataProtection = query[kSecUseDataProtectionKeychain as String] as? Bool
        let context = query[kSecUseAuthenticationContext as String] as? LAContext
        return state.withLock { state in
            state.queriedAccounts.append(account); state.dataProtectionReads.append(dataProtection)
            state.noninteractiveReads.append(context?.interactionNotAllowed == true)
            guard account == ClipboardKeychain.currentAccount, dataProtection == false,
                  query[kSecAttrSynchronizable as String] as? Bool == false else { return (errSecItemNotFound, nil) }
            if let status = state.copyStatus { return (status, nil) }
            return state.current.map { (errSecSuccess, $0) } ?? (errSecItemNotFound, nil)
        }
    }

    func add(_ attributes: [String: Any]) -> OSStatus {
        let value = attributes[kSecValueData as String] as? Data
        let added = Added(dataProtection: attributes[kSecUseDataProtectionKeychain as String] as? Bool,
                          synchronizable: attributes[kSecAttrSynchronizable as String] as? Bool ?? true,
                          account: attributes[kSecAttrAccount as String] as? String ?? "",
                          service: attributes[kSecAttrService as String] as? String ?? "",
                          accessible: attributes[kSecAttrAccessible as String] as? String, value: value)
        return state.withLock { state in
            state.added.append(added)
            if let status = state.addStatus {
                if status == errSecDuplicateItem { state.current = state.winner }
                return status
            }
            state.current = value
            return errSecSuccess
        }
    }
}

/// Test-only software ML-KEM-768 in place of the Secure Enclave. Production code has no
/// software path; this only exercises envelope handling without creating hardware keys.
private final class FakeKEM: ClipboardKEM {
    struct State {
        var available = true
        var createFails = false
        var decapsulateFails = false
        var created = 0
        var decapsulations = 0
        var noninteractive: [Bool] = []
    }
    let state = Mutex(State())
    var isAvailable: Bool { state.withLock { $0.available } }

    func create(context: LAContext) throws -> (representation: Data, publicKey: MLKEM768.PublicKey) {
        try state.withLock { state in
            state.noninteractive.append(context.interactionNotAllowed)
            if state.createFails { throw ClipboardFailure.keyUnavailable }
            state.created += 1
        }
        let key = try MLKEM768.PrivateKey.generate()
        return (key.integrityCheckedRepresentation, key.publicKey)
    }

    func decapsulate(_ encapsulated: Data, representation: Data, context: LAContext) throws -> SymmetricKey {
        try state.withLock { state in
            state.noninteractive.append(context.interactionNotAllowed)
            if state.decapsulateFails { throw ClipboardFailure.keyUnavailable }
            state.decapsulations += 1
        }
        return try MLKEM768.PrivateKey(integrityCheckedRepresentation: representation).decapsulate(encapsulated)
    }
}

private func bytes(_ key: SymmetricKey) -> Data { key.withUnsafeBytes { Data($0) } }

private final class Diagnostics: Sendable {
    private let values = Mutex<[ClipboardKeyDiagnostic]>([])
    func append(_ kind: ClipboardKeyDiagnostic) { values.withLock { $0.append(kind) } }
    var all: [ClipboardKeyDiagnostic] { values.withLock { $0 } }
}

private func keychain(_ backend: FakeKeychain, _ kem: FakeKEM = FakeKEM(), random: @escaping @Sendable () -> Data? = ClipboardKeychain.randomKeyBytes,
                      diagnostics: Diagnostics? = nil) -> ClipboardKeychain {
    ClipboardKeychain(service: "synthetic.clipboard", backend: backend, kem: kem, random: random,
                      diagnostic: { kind in diagnostics?.append(kind) })
}

/// A valid envelope for `key`, as another writer would have stored it.
private func envelope(wrapping key: Data, kem: FakeKEM) throws -> Data {
    let other = FakeKeychain()
    _ = try keychain(other, kem, random: { key }).key(createIfMissing: true)
    return try #require(other.state.withLock { $0.current })
}

@Test func clipboardKeychainCreatesOneDeviceBoundEnvelopeInTheFileBasedKeychain() throws {
    let backend = FakeKeychain(), kem = FakeKEM()
    let diagnostics = Diagnostics()
    let provider = keychain(backend, kem, diagnostics: diagnostics)
    #expect(throws: ClipboardFailure.keyUnavailable) { try provider.key(createIfMissing: false) }
    #expect(diagnostics.all == [.keyMissing])
    #expect(backend.state.withLock { $0.added.isEmpty } && kem.state.withLock { $0.created } == 0)

    let created = try provider.key(createIfMissing: true)
    #expect(created.bitCount == 256)
    let added = try #require(backend.state.withLock { $0.added.first })
    // File-based backend stated explicitly; no accessibility attribute, which that backend ignores.
    #expect(added.dataProtection == false && !added.synchronizable && added.accessible == nil)
    #expect(added.account == "clipboard-history-v2" && added.service == "synthetic.clipboard")
    let stored = try #require(added.value)
    let decoded = try JSONDecoder().decode(ClipboardKeychain.Envelope.self, from: stored)
    #expect(decoded.version == 2 && decoded.encapsulated.count == 1_088 && decoded.wrappedKey.count == 40)
    // The data key itself is never stored: not as raw bytes, and not as a base64 JSON value
    // in an extra field.
    #expect(stored.range(of: bytes(created)) == nil)
    let fields = try #require(try JSONSerialization.jsonObject(with: stored) as? [String: Any])
    #expect(Set(fields.keys) == ["version", "enclaveKey", "encapsulated", "wrappedKey"])
    let keyText = bytes(created).base64EncodedString()
    #expect(!fields.values.contains { ($0 as? String)?.contains(keyText) == true })
    #expect(String(decoding: stored, as: UTF8.self).range(of: keyText) == nil)

    // Later reads unwrap the same item and never add or create another key.
    #expect(bytes(try provider.key(createIfMissing: true)) == bytes(created))
    #expect(bytes(try keychain(backend, kem).key(createIfMissing: false)) == bytes(created))
    #expect(backend.state.withLock { $0.added.count } == 1 && kem.state.withLock { $0.created } == 1)
    #expect(backend.state.withLock { $0.dataProtectionReads.allSatisfy { $0 == false } && $0.noninteractiveReads.allSatisfy { $0 } })
    #expect(kem.state.withLock { $0.noninteractive.allSatisfy { $0 } })
    #expect(diagnostics.all == [.keyMissing])
}

@Test func clipboardKeychainUsesTheWinnerAfterADuplicate() throws {
    let backend = FakeKeychain(), kem = FakeKEM()
    let winner = Data((0..<32).map { UInt8($0) })
    let stored = try envelope(wrapping: winner, kem: kem)
    backend.state.withLock { $0.addStatus = errSecDuplicateItem; $0.winner = stored }
    let key = try keychain(backend, kem).key(createIfMissing: true)
    #expect(bytes(key) == winner)
    #expect(backend.state.withLock { $0.added.count } == 1)
}

@Test(arguments: [
    (errSecInteractionNotAllowed, ClipboardKeyDiagnostic.keyTemporarilyUnavailable),
    (errSecMissingEntitlement, .keyEntitlementMissing),
    (errSecAuthFailed, .keyAccessDenied),
    (errSecIO, .keyReadFailed)
])
func clipboardKeychainNeverCreatesAfterAReadFailure(status: OSStatus, diagnostic: ClipboardKeyDiagnostic) {
    let backend = FakeKeychain(), kem = FakeKEM()
    backend.state.withLock { $0.copyStatus = status }
    let diagnostics = Diagnostics()
    #expect(throws: ClipboardFailure.keyUnavailable) { try keychain(backend, kem, diagnostics: diagnostics).key(createIfMissing: true) }
    #expect(backend.state.withLock { $0.added.isEmpty } && kem.state.withLock { $0.created } == 0)
    #expect(diagnostics.all == [diagnostic])
}

@Test func clipboardKeychainNeverReplacesAnEnvelopeItCannotOpen() throws {
    let kem = FakeKEM()
    let valid = try envelope(wrapping: Data(repeating: 7, count: 32), kem: kem)
    var tampered = try JSONDecoder().decode(ClipboardKeychain.Envelope.self, from: valid)
    var wrapped = tampered.wrappedKey; wrapped[wrapped.startIndex] ^= 1
    tampered = .init(version: 2, enclaveKey: tampered.enclaveKey, encapsulated: tampered.encapsulated, wrappedKey: wrapped)
    let cases: [(Data, ClipboardKeyDiagnostic)] = [
        (Data("not json".utf8), .keyEnvelopeInvalid),
        (try JSONEncoder().encode(ClipboardKeychain.Envelope(version: 3, enclaveKey: Data(), encapsulated: Data(),
                                                             wrappedKey: Data(count: 40))), .keyEnvelopeInvalid),
        (try JSONEncoder().encode(tampered), .keyEnvelopeInvalid)
    ]
    for (item, expected) in cases {
        let backend = FakeKeychain()
        backend.state.withLock { $0.current = item }
        let diagnostics = Diagnostics()
        #expect(throws: ClipboardFailure.keyUnavailable) { try keychain(backend, kem, diagnostics: diagnostics).key(createIfMissing: true) }
        #expect(diagnostics.all == [expected])
        #expect(backend.state.withLock { $0.added.isEmpty && $0.current == item })
    }
    // A locked or unavailable Secure Enclave key is temporary inaccessibility, not absence.
    let backend = FakeKeychain()
    backend.state.withLock { $0.current = valid }
    kem.state.withLock { $0.decapsulateFails = true }
    let diagnostics = Diagnostics()
    #expect(throws: ClipboardFailure.keyUnavailable) { try keychain(backend, kem, diagnostics: diagnostics).key(createIfMissing: true) }
    #expect(diagnostics.all == [.keyHardwareFailed])
    #expect(backend.state.withLock { $0.added.isEmpty } && kem.state.withLock { $0.created } == 1)
}

@Test func clipboardKeychainFailsClosedWithoutHardwareRandomnessOrStorage() throws {
    // No Secure Enclave: no software fallback, nothing stored.
    let noHardware = FakeKEM(); noHardware.state.withLock { $0.available = false }
    let first = FakeKeychain()
    let diagnostics = Diagnostics()
    #expect(throws: ClipboardFailure.keyUnavailable) { try keychain(first, noHardware, diagnostics: diagnostics).key(createIfMissing: true) }
    #expect(first.state.withLock { $0.added.isEmpty } && noHardware.state.withLock { $0.created } == 0)

    let failing = FakeKEM(); failing.state.withLock { $0.createFails = true }
    let second = FakeKeychain()
    #expect(throws: ClipboardFailure.keyUnavailable) { try keychain(second, failing, diagnostics: diagnostics).key(createIfMissing: true) }
    #expect(second.state.withLock { $0.added.isEmpty })

    let third = FakeKeychain()
    #expect(throws: ClipboardFailure.keyUnavailable) { try keychain(third, random: { nil }, diagnostics: diagnostics).key(createIfMissing: true) }
    #expect(third.state.withLock { $0.added.isEmpty })

    let fourth = FakeKeychain(); fourth.state.withLock { $0.addStatus = errSecIO }
    #expect(throws: ClipboardFailure.keyUnavailable) { try keychain(fourth, diagnostics: diagnostics).key(createIfMissing: true) }
    #expect(fourth.state.withLock { $0.current == nil })
    #expect(diagnostics.all == [.keyHardwareUnavailable, .keyHardwareFailed, .keyRandomFailed, .keyWriteFailed])
    #expect(ClipboardKeychain.readDiagnostic(errSecMissingEntitlement) == .keyEntitlementMissing)
}

@Test func clipboardKeyEncryptionKeyIsContextSeparated() throws {
    let shared = SymmetricKey(size: .bits256)
    let kek = ClipboardKeychain.keyEncryptionKey(shared)
    #expect(bytes(kek) != bytes(shared))
    let data = SymmetricKey(size: .bits256)
    let wrapped = try AES.KeyWrap.wrap(data, using: kek)
    #expect(bytes(try AES.KeyWrap.unwrap(wrapped, using: kek)) == bytes(data))
    // The raw shared secret, or a key derived for another purpose, cannot unwrap it.
    #expect(throws: (any Error).self) { try AES.KeyWrap.unwrap(wrapped, using: shared) }
    let other = HKDF<SHA256>.deriveKey(inputKeyMaterial: shared, salt: ClipboardKeychain.kekSalt,
                                       info: Data("MacManager.clipboard|v3".utf8), outputByteCount: 32)
    #expect(throws: (any Error).self) { try AES.KeyWrap.unwrap(wrapped, using: other) }
}

@Test func clipboardLegacyKeyIsReadOnlyFromTheFileBasedKeychain() {
    let backend = FakeKeychain(), kem = FakeKEM()
    let diagnostics = Diagnostics()
    #expect(throws: ClipboardFailure.keyUnavailable) { try keychain(backend, kem, diagnostics: diagnostics).legacyKey() }
    #expect(backend.state.withLock { $0.added.isEmpty } && kem.state.withLock { $0.created } == 0)
    #expect(backend.state.withLock { $0.queriedAccounts == ["clipboard-history-v1"] && $0.dataProtectionReads == [false] })
    #expect(diagnostics.all == [.keyMissing])
}
