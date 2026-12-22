import Foundation
import SQLite3

struct ClipboardStoredRecord: Equatable, Sendable {
    let record: ClipboardRecord
    /// Which ciphertext generation is authoritative for this row.
    let format: ClipboardCipherFormat
    /// Set when a v1 row was re-encrypted and its v1 files still await verified removal.
    let migratedAt: Date?
}

/// Synchronous actor-confined SQL storage. No second actor or queue can reorder transactions.
final class ClipboardSQLStore {
    let directory: URL
    private let files = FileManager.default
    private var connection: Connection?
    init(directory: URL) { self.directory = directory }
    var databaseURL: URL { directory.appendingPathComponent("history.sqlite") }
    var databaseBytes: Int {
        (try? files.attributesOfItem(atPath: databaseURL.path)[.size] as? NSNumber)?.intValue ?? 0
    }
    func close() { connection = nil }
    private final class Connection: @unchecked Sendable {
        let handle: OpaquePointer
        init(_ handle: OpaquePointer) { self.handle = handle }
        deinit { sqlite3_close(handle) }
    }
    func open() throws {
        guard connection == nil else { return }
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        var location = directory
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try location.setResourceValues(values)
        var handle: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let handle else {
            if let handle { sqlite3_close(handle) }
            throw ClipboardFailure.storage
        }
        connection = Connection(handle)
        do {
            sqlite3_busy_timeout(handle, 1_000)
            guard try [0, 1, Self.schemaVersion].contains(schemaVersion()) else { throw ClipboardFailure.storage }
            try execute("PRAGMA journal_mode=DELETE")
            try execute("PRAGMA synchronous=FULL")
            try migrateSchema()
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: databaseURL.path)
        } catch {
            connection = nil
            throw ClipboardFailure.storage
        }
    }

    /// Schema 2 adds the per-row ciphertext format. Builds before it accept only schema 0 or 1
    /// and refuse to open this store, so they can never read a v2-only row as damaged and
    /// prune it, or insert rows without a format.
    static let schemaVersion: Int32 = 2

    private func schemaVersion() throws -> Int32 {
        let version = try statement("PRAGMA user_version")
        defer { sqlite3_finalize(version) }
        guard sqlite3_step(version) == SQLITE_ROW else { throw ClipboardFailure.storage }
        return sqlite3_column_int(version, 0)
    }

    /// Creates a new store, or upgrades the original schema 1 table, in one transaction.
    /// Existing rows keep their data and default to format 1, which is read with the legacy
    /// key and re-encrypted later. An interrupted upgrade leaves schema 1 untouched.
    private func migrateSchema() throws {
        try execute("BEGIN IMMEDIATE")
        do {
            // Re-read under the write lock: another process may have upgraded meanwhile.
            let schema = try schemaVersion()
            if schema != Self.schemaVersion {
                guard schema == 0 || schema == 1 else { throw ClipboardFailure.storage }
                try execute("CREATE TABLE IF NOT EXISTS entries (id TEXT PRIMARY KEY NOT NULL, kind TEXT NOT NULL, captured REAL NOT NULL, bytes INTEGER NOT NULL, format INTEGER NOT NULL DEFAULT 1, migrated REAL)")
                try execute("CREATE INDEX IF NOT EXISTS entries_captured ON entries(captured DESC, id ASC)")
                let columns = try columnNames()
                if !columns.contains("format") { try execute("ALTER TABLE entries ADD COLUMN format INTEGER NOT NULL DEFAULT 1") }
                if !columns.contains("migrated") { try execute("ALTER TABLE entries ADD COLUMN migrated REAL") }
                try execute("PRAGMA user_version=\(Self.schemaVersion)")
            }
            guard try columnNames().isSuperset(of: ["id", "kind", "captured", "bytes", "format", "migrated"]) else {
                throw ClipboardFailure.storage
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func columnNames() throws -> Set<String> {
        let query = try statement("PRAGMA table_info(entries)")
        defer { sqlite3_finalize(query) }
        var names: Set<String> = []
        while true {
            let status = sqlite3_step(query)
            if status == SQLITE_DONE { return names }
            guard status == SQLITE_ROW, let name = sqlite3_column_text(query, 1) else { throw ClipboardFailure.storage }
            names.insert(String(cString: name))
        }
    }

    func records(id: UUID? = nil, limit: Int? = nil) throws -> [ClipboardRecord] {
        try storedRecords(id: id, limit: limit).map(\.record)
    }

    /// Reads newest-first metadata and rejects invalid SQLite types or values before they reach retention.
    func storedRecords(id: UUID? = nil, limit: Int? = nil) throws -> [ClipboardStoredRecord] {
        let selection = id == nil ? "" : " WHERE id = ?"
        let bound = limit.map { " LIMIT \($0)" } ?? ""
        let query = try statement("SELECT id, kind, captured, bytes, format, migrated FROM entries" + selection + " ORDER BY captured DESC, id ASC" + bound)
        defer { sqlite3_finalize(query) }
        if let id { bind(id.uuidString, to: query, at: 1) }
        var result: [ClipboardStoredRecord] = []
        while true {
            let status = sqlite3_step(query)
            if status == SQLITE_DONE { return result }
            // SQLite coerces malformed text to numeric zero. Validate storage types first
            // so a corrupt timestamp cannot make retention delete an otherwise valid payload.
            guard status == SQLITE_ROW,
                  sqlite3_column_type(query, 0) == SQLITE_TEXT,
                  sqlite3_column_type(query, 1) == SQLITE_TEXT,
                  [SQLITE_INTEGER, SQLITE_FLOAT].contains(sqlite3_column_type(query, 2)),
                  sqlite3_column_type(query, 3) == SQLITE_INTEGER,
                  sqlite3_column_type(query, 4) == SQLITE_INTEGER,
                  [SQLITE_NULL, SQLITE_INTEGER, SQLITE_FLOAT].contains(sqlite3_column_type(query, 5)),
                  let idText = sqlite3_column_text(query, 0), let id = UUID(uuidString: String(cString: idText)),
                  let kindText = sqlite3_column_text(query, 1), let kind = ClipboardKind(rawValue: String(cString: kindText)),
                  let format = ClipboardCipherFormat(rawValue: Int(sqlite3_column_int64(query, 4))) else {
                throw ClipboardFailure.storage
            }
            let captured = sqlite3_column_double(query, 2)
            let bytes = sqlite3_column_int64(query, 3)
            guard captured.isFinite, bytes > 0, bytes <= 30_000_000 else { throw ClipboardFailure.storage }
            var migratedAt: Date?
            if sqlite3_column_type(query, 5) != SQLITE_NULL {
                let migrated = sqlite3_column_double(query, 5)
                guard migrated.isFinite else { throw ClipboardFailure.storage }
                migratedAt = Date(timeIntervalSince1970: migrated)
            }
            let record = ClipboardRecord(id: id, kind: kind, capturedAt: Date(timeIntervalSince1970: captured), storedBytes: Int(bytes))
            result.append(ClipboardStoredRecord(record: record, format: format, migratedAt: migratedAt))
        }
    }

    /// Switches one verified v1 row to v2. A single UPDATE is atomic; it changes nothing if
    /// the row was deleted or already switched.
    func markMigrated(_ id: UUID, at date: Date) throws -> Bool {
        let query = try statement("UPDATE entries SET format = 2, migrated = ? WHERE id = ? AND format = 1")
        defer { sqlite3_finalize(query) }
        sqlite3_bind_double(query, 1, date.timeIntervalSince1970)
        bind(id.uuidString, to: query, at: 2)
        guard sqlite3_step(query) == SQLITE_DONE, let connection else { throw ClipboardFailure.storage }
        return sqlite3_changes(connection.handle) == 1
    }

    /// Marks the v1 files of one migrated v2 row as removed.
    func clearMigrated(_ id: UUID) throws {
        let query = try statement("UPDATE entries SET migrated = NULL WHERE id = ? AND format = 2")
        defer { sqlite3_finalize(query) }
        bind(id.uuidString, to: query, at: 1)
        guard sqlite3_step(query) == SQLITE_DONE else { throw ClipboardFailure.storage }
    }

    func statement(_ sql: String) throws -> OpaquePointer {
        var query: OpaquePointer?
        guard let connection, sqlite3_prepare_v2(connection.handle, sql, -1, &query, nil) == SQLITE_OK, let query else {
            throw ClipboardFailure.storage
        }
        return query
    }
    func execute(_ sql: String) throws {
        guard let connection, sqlite3_exec(connection.handle, sql, nil, nil, nil) == SQLITE_OK else { throw ClipboardFailure.storage }
    }
    /// Holds the write lock shared by every process using this store while `body` runs.
    /// Transactions do not nest.
    func transaction<Result>(_ body: () throws -> Result) throws -> Result {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }
    func bind(_ text: String, to query: OpaquePointer, at index: Int32) {
        text.withCString { ptr in
            _ = sqlite3_bind_text(query, index, ptr, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
    }
}
