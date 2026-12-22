// Quick Look preview policy inspired by Tinycast 8ecfcffecd / d24fbaf0a3.
// Copyright (C) 2026 Abue Ammar. AGPL-3.0-or-later; used under version 3.
// Modified 2026-12-22: strict local root boundaries and private 0700 temp-file lifecycle.
import Foundation

public enum LauncherQuickLookPolicy {
    /// Determines whether a launcher entry may be opened in Quick Look.
    public static func canPreview(
        _ entry: LauncherEntry,
        filesEnabled: Bool,
        folders: [URL],
        clipboardSuspended: Bool,
        clipboardEntryDamaged: (UUID) -> Bool = { _ in false },
        fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) -> Bool {
        switch entry.action {
        case .file(let url):
            return filesEnabled
                && LauncherFileSearch.isWithinRoots(url, roots: folders)
                && fileExists(url)
        case .clipboard(let id):
            return !clipboardSuspended && !clipboardEntryDamaged(id)
        case .copy, .application, .section, .systemSettings:
            return false
        }
    }
}

/// Manages materialized clipboard preview files inside a private `0700` temporary directory.
/// Every file is securely overwritten and removed when switching items, closing Quick Look,
/// hiding the launcher, or suspending clipboard access.
public final class LauncherQuickLookTempStore: @unchecked Sendable {
    private let lock = NSLock()
    private let fileManager = FileManager.default
    private let directory: URL
    private var currentFile: URL?
    private var pendingRemovals: Set<URL> = []
    private static let directoryPrefix = "MacManagerQuickLook-"

    public init(directory: URL? = nil) {
        self.directory = directory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent(Self.directoryPrefix + "\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
    }

    /// Removes previews left by processes that ended without cleanup. Call before writing any preview:
    /// a directory carrying this process's own identifier is then a leftover from a reused PID.
    public static func removeAbandonedDirectories(
        in parent: URL = FileManager.default.temporaryDirectory,
        isRunning: (Int32) -> Bool = { $0 != getpid() && (kill($0, 0) == 0 || errno == EPERM) }
    ) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: parent.path) else { return }
        for name in names where name.hasPrefix(directoryPrefix) {
            guard let pid = Int32(name.dropFirst(directoryPrefix.count)), pid > 0, !isRunning(pid) else { continue }
            LauncherQuickLookTempStore(directory: parent.appendingPathComponent(name, isDirectory: true)).cleanupAll()
        }
    }

    public var currentURL: URL? {
        lock.withLock { currentFile }
    }

    public var directoryURL: URL { directory }

    @discardableResult
    public func writePreview(data: Data, fileExtension: String, id: UUID = UUID()) throws -> URL {
        lock.lock()
        defer { lock.unlock() }
        removeCurrentLocked()
        try ensureDirectoryLocked()
        let sanitizedExt = Self.sanitizedExtension(fileExtension)
        let url = directory.appendingPathComponent("\(id.uuidString).\(sanitizedExt)", isDirectory: false)
        try data.write(to: url, options: .atomic)
        try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        currentFile = url
        return url
    }

    public func clearCurrent() {
        lock.lock()
        defer { lock.unlock() }
        removeCurrentLocked()
    }

    public func cleanupAll() {
        lock.lock()
        defer { lock.unlock() }
        removeCurrentLocked()
        // Never follow a link planted in place of the directory.
        if isRealDirectory(directory),
           let items = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            for item in items { Self.secureRemove(item, fileManager: fileManager) }
        }
        try? fileManager.removeItem(at: directory)
    }

    private func ensureDirectoryLocked() throws {
        if !isRealDirectory(directory) {
            // Removes a file or a symbolic link itself, never the link's target.
            try? fileManager.removeItem(at: directory)
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
        }
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }

    private func isRealDirectory(_ url: URL) -> Bool {
        // attributesOfItem does not traverse a final symbolic link.
        (try? fileManager.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeDirectory
    }

    private func removeCurrentLocked() {
        if let url = currentFile {
            currentFile = nil
            pendingRemovals.insert(url)
        }
        for url in pendingRemovals {
            Self.secureRemove(url, fileManager: fileManager)
            if !fileManager.fileExists(atPath: url.path) {
                pendingRemovals.remove(url)
            }
        }
    }

    private static func secureRemove(_ url: URL, fileManager: FileManager) {
        let descriptor = open(url.path, O_WRONLY | O_NOFOLLOW | O_NONBLOCK)
        if descriptor >= 0 {
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            if let size = try? handle.seekToEnd(), size > 0 {
                let zeros = Data(count: Int(min(size, 65_536)))
                try? handle.seek(toOffset: 0)
                var remaining = size
                while remaining > 0 {
                    let chunk = Int(min(remaining, UInt64(zeros.count)))
                    if chunk == zeros.count {
                        try? handle.write(contentsOf: zeros)
                    } else {
                        try? handle.write(contentsOf: zeros.prefix(chunk))
                    }
                    remaining -= UInt64(chunk)
                }
                try? handle.synchronize()
            }
            try? handle.close()
        }
        try? fileManager.removeItem(at: url)
    }

    private static func sanitizedExtension(_ raw: String) -> String {
        let lower = raw.lowercased()
        let allowed = lower.filter { ("a"..."z").contains($0) || ("0"..."9").contains($0) }
        return allowed.isEmpty ? "txt" : String(allowed.prefix(8))
    }

    deinit {
        removeCurrentLocked()
    }
}
