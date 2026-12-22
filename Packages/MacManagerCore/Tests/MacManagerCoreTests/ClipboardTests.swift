import AppKit
import CryptoKit
import Foundation
import ImageIO
import Security
import Synchronization
import Testing
@testable import MacManagerCore

private struct ClipboardTestKey: ClipboardKeyProviding {
    let value = SymmetricKey(size: .bits256)
    func key(createIfMissing: Bool) throws -> SymmetricKey { value }
}
private struct MissingClipboardKey: ClipboardKeyProviding {
    func key(createIfMissing: Bool) throws -> SymmetricKey { throw ClipboardFailure.keyUnavailable }
}
private func clipboardDirectory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("MacManagerCoreClipboard-\(UUID().uuidString)")
}

@Test func clipboardRetentionAppliesAgeCountAndBytesTogether() {
    let now = Date(timeIntervalSince1970: 1_000_000)
    let records = (0..<5).map { index in
        ClipboardRecord(kind: .text, capturedAt: now.addingTimeInterval(-Double(index) * 86_400), storedBytes: 600_000)
    }
    var settings = ClipboardPreferences()
    settings.maximumDays = 2; settings.maximumCount = 4; settings.maximumMegabytes = 1
    #expect(ClipboardRetention.retained(records, preferences: settings, now: now).map(\.id) == [records[0].id])
    settings.maximumMegabytes = 10
    #expect(ClipboardRetention.retained(records, preferences: settings, now: now).count == 2)
    settings.maximumCount = 1
    #expect(ClipboardRetention.retained(records, preferences: settings, now: now).count == 1)
}

@Test func clipboardEncryptsContentAndSourceAndSurvivesReopening() async throws {
    let directory = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let key = ClipboardTestKey()
    let repository = ClipboardRepository(directory: directory, keys: key)
    let text = "PRIVATE clipboard Unicode: Zażółć gęślą jaźń\nsecond line" + String(repeating: "\u{0001}", count: 510_000)
    let content = ClipboardContent(kind: .text, data: Data(text.utf8), sourceBundleID: "private.source.app")
    let now = Date(timeIntervalSince1970: 1_000_000)
    try await repository.insert(content, preferences: .init(), now: now)
    let reopened = ClipboardRepository(directory: directory, keys: key)
    let library = try await reopened.load(preferences: .init(), now: now)
    #expect(library.entries.count == 1)
    #expect(library.entries.first?.text == String(text.prefix(300)))
    #expect(library.entries.first?.sourceBundleID == "private.source.app")
    let id = try #require(library.entries.first?.id)
    let restored = try await reopened.restore(id, preferences: .init(), now: now)
    #expect(restored.data == Data(text.utf8))
    for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
        let data = try Data(contentsOf: file)
        #expect(data.range(of: Data(text.utf8)) == nil)
        #expect(data.range(of: Data("private.source.app".utf8)) == nil)
    }
    #expect(library.databaseBytes > 0)
    #expect((try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber)?.intValue == 0o700)
}

@Test func clipboardDuplicateDoesNotExtendLifetimeAndRetentionRunsWithoutCapture() async throws {
    let directory = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repo = ClipboardRepository(directory: directory, keys: ClipboardTestKey())
    let now = Date(timeIntervalSince1970: 1_000_000)
    let text = ClipboardContent(kind: .text, data: Data("same text".utf8))
    try await repo.insert(text, preferences: .init(), now: now)
    try await repo.insert(text, preferences: .init(), now: now.addingTimeInterval(60))
    let library = try await repo.load(preferences: .init(), now: now.addingTimeInterval(60))
    #expect(library.entries.count == 1)
    #expect(library.entries.first?.record.capturedAt == now)
    try await repo.maintain(preferences: .init(), now: now.addingTimeInterval(7 * 86_400))
    #expect(try await repo.load(preferences: .init(), now: now.addingTimeInterval(7 * 86_400)).entries.isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).allSatisfy { !ClipboardPayloadStore.managedExtensions.contains(($0 as NSString).pathExtension) })
}

@Test func clipboardMissingKeyPreservesHistoryAndDamageIsIsolated() async throws {
    let directory = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let key = ClipboardTestKey()
    let repo = ClipboardRepository(directory: directory, keys: key)
    let now = Date(timeIntervalSince1970: 1_000_000)
    for index in 0..<2 {
        try await repo.insert(ClipboardContent(kind: .text, data: Data("item \(index)".utf8)), preferences: .init(), now: now.addingTimeInterval(Double(index)))
    }
    let library = try await repo.load(preferences: .init(), now: now)
    let before = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    let missing = ClipboardRepository(directory: directory, keys: MissingClipboardKey())
    await #expect(throws: ClipboardFailure.keyUnavailable) { try await missing.load(preferences: .init(), now: now) }
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() == before)
    let first = try #require(library.entries.first)
    try Data("broken".utf8).write(to: directory.appendingPathComponent("\(first.id.uuidString).preview2"))
    let after = try await repo.load(preferences: .init(), now: now)
    #expect(after.entries.filter(\.damaged).count == 1)
    #expect(after.entries.filter { !$0.damaged }.count == 1)
    try await repo.delete([first.id])
    #expect(try await repo.load(preferences: .init(), now: now).entries.count == 1)
}

@Test func clipboardRejectsSwappedCiphertextsAndRemovesOrphans() async throws {
    let directory = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repo = ClipboardRepository(directory: directory, keys: ClipboardTestKey())
    let now = Date(timeIntervalSince1970: 1_000_000)
    for index in 0..<2 {
        try await repo.insert(ClipboardContent(kind: .text, data: Data("item \(index)".utf8)), preferences: .init(), now: now.addingTimeInterval(Double(index)))
    }
    let entries = try await repo.load(preferences: .init(), now: now).entries
    let first = directory.appendingPathComponent("\(entries[0].id.uuidString).payload2")
    let second = directory.appendingPathComponent("\(entries[1].id.uuidString).payload2")
    try Data(contentsOf: first).write(to: second)
    await #expect(throws: ClipboardFailure.damagedEntry) { try await repo.restore(entries[1].id, preferences: .init(), now: now) }
    let orphan = directory.appendingPathComponent("\(UUID().uuidString).payload.pending")
    try Data([1, 2, 3]).write(to: orphan)
    _ = try await repo.load(preferences: .init(), now: now)
    #expect(!FileManager.default.fileExists(atPath: orphan.path))
    try await repo.clear()
    #expect(try await repo.load(preferences: .init(), now: now).entries.isEmpty)
}

@Test func clipboardCleanupKeepsFilesOfAnInsertInAnotherProcess() async throws {
    let directory = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repo = ClipboardRepository(directory: directory, keys: ClipboardTestKey())
    let now = Date(timeIntervalSince1970: 1_000_000)
    try await repo.insert(ClipboardContent(kind: .text, data: Data("first".utf8)), preferences: .init(), now: now)

    // The other process has written its files but not yet committed its row.
    let other = ClipboardSQLStore(directory: directory)
    try other.open()
    try other.execute("BEGIN IMMEDIATE")
    let id = UUID()
    let paths = ["payload2", "preview2"].map { directory.appendingPathComponent("\(id.uuidString).\($0)") }
    for path in paths { try Data([1, 2, 3]).write(to: path) }
    #expect(try await repo.load(preferences: .init(), now: now).entries.count == 1)
    #expect(paths.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    #expect(try await repo.nextExpiration(preferences: .init()) == .distantPast)

    try other.execute("INSERT INTO entries(id, kind, captured, bytes, format) VALUES ('\(id.uuidString)', 'text', 1000000, 6, 2)")
    try other.execute("COMMIT")
    try await repo.maintain(preferences: .init(), now: now)
    #expect(paths.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    #expect(try await repo.nextExpiration(preferences: .init()) != .distantPast)
}

@Test func clipboardPrivacyFiltersMarkersAndEitherSource() {
    for marker in ClipboardPrivacy.ignoredTypes {
        #expect(ClipboardPrivacy.shouldSkip(types: [marker], declaredSource: nil, foregroundSource: nil, exclusions: []))
    }
    #expect(ClipboardPrivacy.shouldSkip(types: [], declaredSource: "secret.app", foregroundSource: "other.app", exclusions: ["secret.app"]))
    #expect(ClipboardPrivacy.shouldSkip(types: [], declaredSource: "other.app", foregroundSource: "secret.app", exclusions: ["secret.app"]))
    #expect(!ClipboardPrivacy.shouldSkip(types: ["public.utf8-plain-text"], declaredSource: nil, foregroundSource: nil, exclusions: []))
}

@Test func clipboardStagedFileClassificationRespectsBoundaries() throws {
    let home = FileManager.default.homeDirectoryForCurrentUser
    func eligible(_ url: URL, _ source: String? = "example.app") -> Bool {
        ClipboardStagedFile(urlString: url.absoluteString, foregroundBundleID: source).isEligible()
    }
    let temp = clipboardDirectory()
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temp) }
    #expect(eligible(temp.appendingPathComponent("image.png"), nil))
    let container = home.appendingPathComponent("Library/Containers/example.app/image.png")
    #expect(eligible(container))
    #expect(!eligible(container, nil))
    #expect(!eligible(container, "other.app"))
    #expect(!eligible(container, "../example.app"))
    #expect(!eligible(home.appendingPathComponent("Documents/image.png")))
    #expect(!eligible(home.appendingPathComponent("Library/Containers/example.app.evil/image.png")))
    #expect(!ClipboardStagedFile(urlString: "https://example.com/image.png", foregroundBundleID: nil).isEligible())
    let escape = temp.appendingPathComponent("escape")
    try FileManager.default.createSymbolicLink(at: escape, withDestinationURL: home)
    #expect(!eligible(escape.appendingPathComponent("Documents/image.png")))
    #expect(!eligible(URL(fileURLWithPath: "/tmp/../../Users/example/image.png")))
}

@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["MM_SYSTEM_TESTS"] == "1", "Requires named pasteboard access"))
func clipboardCapturesOnlyStagedFileImages() async throws {
    let board = NSPasteboard(name: .init("MacManagerTests-\(UUID().uuidString)"))
    defer { board.releaseGlobally() }
    var foreground: String? = "example.app"
    let adapter = SystemClipboardPasteboard(pasteboard: board, foregroundBundleID: { foreground })
    let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    let png = try #require(bitmap.representation(using: .png, properties: [:]))
    func write(_ url: URL, pixels: Data? = nil, marker: String? = nil) {
        let item = NSPasteboardItem()
        item.setString(url.absoluteString, forType: .fileURL)
        item.setString("filename.png", forType: .string)
        if let pixels { item.setData(pixels, forType: .png) }
        if let marker { item.setData(Data(), forType: .init(marker)) }
        board.clearContents()
        #expect(board.writeObjects([item]))
    }
    let temp = clipboardDirectory().appendingPathComponent("image.png")
    write(temp, pixels: png)
    guard case .content(let raw) = adapter.capture(exclusions: []) else { Issue.record("Expected staged image"); return }
    let normalized = try raw.normalized()
    #expect(normalized.kind == .image && normalized.thumbnail != nil)
    let storage = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: storage) }
    let key = ClipboardTestKey()
    let now = Date()
    let repository = ClipboardRepository(directory: storage, keys: key)
    try await repository.insert(normalized, preferences: .init(), now: now)
    let reopened = ClipboardRepository(directory: storage, keys: key)
    let entries = try await reopened.load(preferences: .init(), now: now).entries
    let id = try #require(entries.first?.id)
    let restored = try await reopened.restore(id, preferences: .init(), now: now)
    #expect(restored.kind == .image && restored.data == normalized.data)
    write(temp)
    guard case .skipped = adapter.capture(exclusions: []) else { Issue.record("File without pixels was captured"); return }
    write(temp, pixels: png, marker: "org.nspasteboard.ConcealedType")
    guard case .skipped = adapter.capture(exclusions: []) else { Issue.record("Concealed image was captured"); return }
    write(temp, pixels: png)
    guard case .skipped = adapter.capture(exclusions: ["example.app"]) else { Issue.record("Excluded app was captured"); return }
    foreground = "com.apple.finder"
    guard case .skipped = adapter.capture(exclusions: []) else { Issue.record("Finder file was captured"); return }
    foreground = "example.app"
    write(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/image.png"), pixels: png)
    guard case .content(let file) = adapter.capture(exclusions: []) else { Issue.record("Expected deferred classification"); return }
    #expect(throws: ClipboardStagedFile.Skipped.self) { try file.normalized() }
    write(temp, pixels: Data(count: 40_000_001))
    guard case .rejected(.tooLarge) = adapter.capture(exclusions: []) else { Issue.record("Oversized image was accepted"); return }
}

@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["MM_SYSTEM_TESTS"] == "1", "Requires MM_SYSTEM_TESTS=1 and system services access")) func clipboardAdapterRoundTripsSyntheticTextAndImageWithoutGeneralClipboard() throws {
    let board = NSPasteboard(name: .init("MacManagerTests-\(UUID().uuidString)"))
    defer { board.releaseGlobally() }
    let adapter = SystemClipboardPasteboard(pasteboard: board, foregroundBundleID: { nil })
    #expect(adapter.access == .allowed)
    board.clearContents()
    board.setString("Zażółć\nline two", forType: .string)
    guard case .content(let raw) = adapter.capture(exclusions: []) else { Issue.record("Expected synthetic text"); return }
    let text = try raw.normalized()
    #expect(text.data == Data("Zażółć\nline two".utf8))
    try adapter.restore(ClipboardRestoredContent(kind: text.kind, data: text.data))
    #expect(board.string(forType: .string) == "Zażółć\nline two")
    guard case .skipped = adapter.capture(exclusions: []) else { Issue.record("Own restore was captured"); return }
    let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    let png = try #require(bitmap.representation(using: .png, properties: [:]))
    board.clearContents(); board.setData(png, forType: .png)
    guard case .content(let imageRaw) = adapter.capture(exclusions: []) else { Issue.record("Expected synthetic image"); return }
    let image = try imageRaw.normalized()
    #expect(image.kind == .image && image.thumbnail != nil)
    try adapter.restore(ClipboardRestoredContent(kind: .image, data: image.data))
    #expect(board.data(forType: .png) == image.data)
    board.clearContents(); board.setString("ignored", forType: .string)
    board.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
    guard case .skipped = adapter.capture(exclusions: []) else { Issue.record("Confidential content was captured"); return }
}

@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["MM_SYSTEM_TESTS"] == "1", "Requires MM_SYSTEM_TESTS=1 and system services access")) func clipboardAdapterPrefersTextOverImageRepresentations() throws {
    let board = NSPasteboard(name: .init("MacManagerTests-\(UUID().uuidString)"))
    defer { board.releaseGlobally() }
    let adapter = SystemClipboardPasteboard(pasteboard: board, foregroundBundleID: { nil })
    let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    for (type, format) in [(NSPasteboard.PasteboardType.png, NSBitmapImageRep.FileType.png), (.tiff, .tiff)] {
        let image = try #require(bitmap.representation(using: format, properties: [:]))
        func write(_ text: String) {
            let item = NSPasteboardItem()
            item.setData(image, forType: type)
            item.setString(text, forType: .string)
            board.clearContents()
            #expect(board.writeObjects([item]))
        }
        write("Zażółć\t42")
        guard case .content(let raw) = adapter.capture(exclusions: []) else {
            Issue.record("Expected mixed-format text"); return
        }
        let content = try raw.normalized()
        #expect(content.kind == .text)
        #expect(content.data == Data("Zażółć\t42".utf8))
        try adapter.restore(ClipboardRestoredContent(kind: content.kind, data: content.data))
        #expect(board.string(forType: .string) == "Zażółć\t42")
        #expect(board.data(forType: .png) == nil)

        write("")
        guard case .content(let imageRaw) = adapter.capture(exclusions: []) else {
            Issue.record("Expected image with empty text"); return
        }
        #expect(try imageRaw.normalized().kind == .image)

        write(String(repeating: "x", count: ClipboardContent.maximumTextBytes + 1))
        guard case .rejected(.tooLarge) = adapter.capture(exclusions: []) else {
            Issue.record("Oversized text must not fall back to an image"); return
        }
    }
}

@MainActor private final class ClipboardMock: ClipboardPasteboard {
    var changeCount = 0
    var access = ClipboardAccess.allowed
    var captures = 0
    var requests = 0
    var requestedAccess: ClipboardAccess?
    var text = "initial"
    var restored: Data?
    var writeFails = false
    func requestAccess() {
        requests += 1
        if let requestedAccess { access = requestedAccess }
    }
    func capture(exclusions: Set<String>) -> ClipboardCapture {
        captures += 1
        return .content(ClipboardRawContent(kind: .text, data: Data(text.utf8)))
    }
    func restore(_ content: ClipboardRestoredContent) throws {
        if writeFails { throw ClipboardFailure.writeFailed }; restored = content.data; changeCount += 1 }
    func copy(_ text: String) { self.text = text; changeCount += 1 }
}

@MainActor @Test(arguments: [ClipboardAccess.needsPermission, .denied])
func clipboardPermissionRequiresExplicitActionAndFreshCopy(initialAccess: ClipboardAccess) async throws {
    let directory = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let mock = ClipboardMock(); mock.access = initialAccess
    let repo = ClipboardRepository(directory: directory, keys: ClipboardTestKey())
    var settings = ClipboardPreferences(); settings.enabled = true
    let service = ClipboardService(preferences: settings, pasteboard: mock, repository: repo, storageExists: false)
    await service.start()
    defer { service.stop() }
    mock.copy("before permission")
    for _ in 0..<3 { service.poll() }
    #expect(service.status == (initialAccess == .denied ? .denied : .needsPermission))
    #expect(mock.requests == 0 && mock.captures == 0 && service.pollingSeconds == 5)

    // A rejected explicit request must not start capture or trigger automatic retries.
    mock.requestedAccess = .denied
    service.requestAccess(); service.poll()
    #expect(service.status == .denied && mock.requests == 1 && mock.captures == 0)
    mock.requestedAccess = .allowed
    service.requestAccess(); service.poll()
    #expect(service.status == .recording && service.pollingSeconds == 0.5)
    #expect(mock.requests == 2 && mock.captures == 0 && service.entries.isEmpty)
    mock.copy("after permission"); service.poll()
    #expect(await waitUntil { service.entries.count == 1 })
    #expect(service.entries.first?.text == "after permission")
}

@MainActor @Test(arguments: [ClipboardAccess.needsPermission, .denied])
func clipboardRevocationCancelsPendingCaptureAndPreservesHistory(revokedAccess: ClipboardAccess) async throws {
    let directory = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let key = ClipboardTestKey()
    let repo = ClipboardRepository(directory: directory, keys: key)
    let mock = ClipboardMock()
    var settings = ClipboardPreferences(); settings.enabled = true
    let service = ClipboardService(preferences: settings, pasteboard: mock, repository: repo, storageExists: false)
    await service.start()
    defer { service.stop() }
    mock.copy("saved before revocation"); service.poll()
    #expect(await waitUntil { service.entries.count == 1 })
    let id = try #require(service.entries.first?.id)

    // Revoke before the asynchronous capture can normalize or persist this copy.
    mock.copy("pending when revoked"); service.poll()
    mock.access = revokedAccess; service.poll()
    #expect(service.status == (revokedAccess == .denied ? .denied : .needsPermission))
    mock.copy("copied without permission"); service.poll()
    #expect(mock.captures == 2 && mock.requests == 0 && service.entries.map(\.id) == [id])
    let reopened = ClipboardRepository(directory: directory, keys: key)
    #expect(try await reopened.load(preferences: settings, now: Date()).entries.map(\.id) == [id])

    mock.access = .allowed; service.poll()
    #expect(mock.captures == 2 && service.entries.map(\.id) == [id])
    mock.copy("saved after regrant"); service.poll()
    #expect(await waitUntil { service.entries.count == 2 })
    #expect(Set(service.entries.compactMap(\.text)) == ["saved before revocation", "saved after regrant"])
    #expect(try await reopened.load(preferences: settings, now: Date()).entries.count == 2)
}

@MainActor @Test func clipboardRestartKeepsHistoryAndPermissionWithoutImportingBaseline() async throws {
    let directory = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let key = ClipboardTestKey()
    let mock = ClipboardMock()
    var settings = ClipboardPreferences(); settings.enabled = true
    let first = ClipboardService(preferences: settings, pasteboard: mock,
        repository: ClipboardRepository(directory: directory, keys: key), storageExists: false)
    await first.start()
    mock.copy("saved before restart"); first.poll()
    #expect(await waitUntil { first.entries.count == 1 })
    let id = try #require(first.entries.first?.id)
    first.stop()
    mock.copy("present at restart")
    let second = ClipboardService(preferences: settings, pasteboard: mock,
        repository: ClipboardRepository(directory: directory, keys: key), storageExists: true)
    await second.start()
    defer { second.stop() }
    second.poll()
    #expect(second.status == .recording && second.entries.map(\.id) == [id])
    #expect(mock.requests == 0 && mock.captures == 1)
    mock.copy("saved after restart"); second.poll()
    #expect(await waitUntil { second.entries.count == 2 })
}

@MainActor @Test func clipboardPermissionRequestsAreBlockedWhenDisabledOrSuspended() async throws {
    let directory = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let mock = ClipboardMock(); mock.access = .needsPermission
    var settings = ClipboardPreferences(); settings.enabled = false
    let service = ClipboardService(preferences: settings, pasteboard: mock,
        repository: ClipboardRepository(directory: directory, keys: ClipboardTestKey()), storageExists: false)
    await service.start()
    defer { service.stop() }
    service.requestAccess(); service.poll()
    #expect(service.status == .disabled && mock.requests == 0 && mock.captures == 0)
    settings.enabled = true; await service.updatePreferences(settings)
    await service.setSuspended(true)
    service.requestAccess(); service.poll()
    #expect(service.status == .locked && mock.requests == 0 && mock.captures == 0)
}

@MainActor @Test func clipboardCancelledRestoreDoesNotWriteOrDuplicate() async throws {
    let directory = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let mock = ClipboardMock()
    let repo = ClipboardRepository(directory: directory, keys: ClipboardTestKey())
    var settings = ClipboardPreferences(); settings.enabled = true
    let service = ClipboardService(preferences: settings, pasteboard: mock, repository: repo, storageExists: false)
    await service.start()
    mock.copy("cancelled restore"); service.poll()
    #expect(await waitUntil(timeout: .seconds(3)) { service.entries.count == 1 })
    let id = try #require(service.entries.first?.id)
    let task = Task { await service.restore(id) }
    task.cancel()
    _ = await task.value
    #expect(mock.restored == nil && service.restoredID == nil && service.failure == nil)
    await service.restore(id); service.poll()
    #expect(mock.restored == Data("cancelled restore".utf8) && service.entries.count == 1)
    service.stop()
}

@MainActor @Test func clipboardServiceSkipsBaselinePauseDenialAndOwnRestore() async throws {
    let directory = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let mock = ClipboardMock()
    let repo = ClipboardRepository(directory: directory, keys: ClipboardTestKey())
    var settings = ClipboardPreferences(); settings.enabled = true
    let service = ClipboardService(preferences: settings, pasteboard: mock, repository: repo, storageExists: false)
    await service.start(); service.poll()
    #expect(mock.captures == 0)
    mock.copy("new copy"); service.poll()
    #expect(await waitUntil(timeout: .seconds(3)) { service.entries.count == 1 })
    let id = try #require(service.entries.first?.id)
    await service.restore(id); service.poll()
    #expect(mock.restored == Data("new copy".utf8) && mock.captures == 1)
    settings.paused = true; await service.updatePreferences(settings)
    mock.copy("during pause"); service.poll()
    settings.paused = false; await service.updatePreferences(settings); service.poll()
    #expect(mock.captures == 1)
    mock.access = .denied; mock.copy("denied"); service.poll()
    #expect(service.status == .denied && mock.requests == 0 && mock.captures == 1)
    mock.access = .allowed; service.poll()
    #expect(mock.captures == 1)
    await service.setSuspended(true)
    #expect(service.entries.isEmpty && service.status == .locked)
    mock.copy("while locked")
    await service.setSuspended(false); service.poll()
    #expect(mock.captures == 1 && service.entries.count == 1)
    await service.clear()
    #expect(service.entries.isEmpty && mock.restored == Data("new copy".utf8))
    service.stop()
}

@MainActor @Test func clipboardCancellationDoesNotStoreAfterPause() async throws {
    let directory = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let mock = ClipboardMock()
    let repo = ClipboardRepository(directory: directory, keys: ClipboardTestKey())
    var settings = ClipboardPreferences(); settings.enabled = true
    let service = ClipboardService(preferences: settings, pasteboard: mock, repository: repo, storageExists: false)
    await service.start()
    mock.copy("pending"); service.poll()
    settings.paused = true
    await service.updatePreferences(settings)
    #expect(try await repo.load(preferences: settings, now: Date()).entries.isEmpty)
    service.stop()
}

/// Uses a dedicated synthetic service name in the file-based Keychain and deletes only that
/// exact item. The Secure Enclave key exists only inside the deleted envelope.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MM_SYSTEM_TESTS"] == "1", "Requires MM_SYSTEM_TESTS=1 and system services access")) func clipboardDeviceKeyPersistsWithoutSyncOrFallback() throws {
    let name = "dev.macmanager.tests.clipboard.\(UUID().uuidString)"
    let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
        kSecUseDataProtectionKeychain as String: false,
        kSecAttrService as String: name, kSecAttrAccount as String: "clipboard-history-v2",
        kSecAttrSynchronizable as String: false]
    let dataProtection: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
        kSecUseDataProtectionKeychain as String: true, kSecAttrService as String: name]
    defer { SecItemDelete(query as CFDictionary) }
    let provider = ClipboardKeychain(service: name)
    #expect(throws: ClipboardFailure.keyUnavailable) { try provider.key(createIfMissing: false) }
    let first = try provider.key(createIfMissing: true)
    let second = try ClipboardKeychain(service: name).key(createIfMissing: false)
    #expect(first.withUnsafeBytes { Data($0) } == second.withUnsafeBytes { Data($0) })
    var read = query
    read[kSecReturnData as String] = true
    var item: CFTypeRef?
    #expect(SecItemCopyMatching(read as CFDictionary, &item) == errSecSuccess)
    let stored = try #require(item as? Data)
    #expect(stored.range(of: first.withUnsafeBytes { Data($0) }) == nil)
    #expect(try JSONDecoder().decode(ClipboardKeychain.Envelope.self, from: stored).version == 2)
    #expect(SecItemCopyMatching(dataProtection as CFDictionary, nil) != errSecSuccess)
}

@Test func clipboardInsertReturnsRetentionDeltaAndDuplicateDoesNotAddAnEntry() async throws {
    let directory = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repo = ClipboardRepository(directory: directory, keys: ClipboardTestKey())
    var preferences = ClipboardPreferences(); preferences.maximumCount = 1
    let now = Date()
    let first = try await repo.insert(ClipboardContent(kind: .text, data: Data("first".utf8)), preferences: preferences, now: now)
    let firstID = try #require(first.inserted?.id)
    let second = try await repo.insert(ClipboardContent(kind: .text, data: Data("second".utf8)), preferences: preferences, now: now.addingTimeInterval(1))
    #expect(second.removed == [firstID])
    #expect(second.inserted?.text == "second")
    let duplicate = try await repo.insert(ClipboardContent(kind: .text, data: Data("second".utf8)), preferences: preferences, now: now.addingTimeInterval(2))
    #expect(duplicate.inserted == nil && duplicate.removed.isEmpty)
    #expect(try await repo.maintain(preferences: preferences, now: now.addingTimeInterval(3)).isEmpty)
    #expect(try await repo.load(preferences: preferences, now: now.addingTimeInterval(3)).entries.map(\.id) == [second.inserted!.id])
}

@MainActor @Test func clipboardUnchangedMaintenanceDoesNotRepublishOrDecryptHistory() async throws {
    let directory = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repo = ClipboardRepository(directory: directory, keys: ClipboardTestKey())
    var preferences = ClipboardPreferences(); preferences.enabled = true
    let mock = ClipboardMock()
    let service = ClipboardService(preferences: preferences, pasteboard: mock, repository: repo, storageExists: false)
    await service.start()
    mock.copy("first"); service.poll()
    #expect(await waitUntil { service.entries.count == 1 })
    let first = try #require(service.entries.first)
    // A normal insert must reuse the already loaded first entry, not reread its preview.
    try Data("damaged on disk".utf8).write(to: directory.appendingPathComponent("\(first.id).preview2"))
    mock.copy("second"); service.poll()
    #expect(await waitUntil { service.entries.count == 2 })
    #expect(service.entries.first(where: { $0.id == first.id })?.text == "first")
    let revision = service.revision
    await service.maintain()
    #expect(service.revision == revision)
    // A full, uncached reopen still checks ciphertext integrity.
    let reopened = try await repo.load(preferences: preferences, now: Date())
    #expect(reopened.entries.first(where: { $0.id == first.id })?.damaged == true)
    await service.setSuspended(true)
    #expect(service.entries.isEmpty)
    service.stop()
}

@Test func clipboardSearchFindsFullTextAndRespectsOrderLimitAndCancellation() async throws {
    let directory = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = ClipboardRepository(directory: directory, keys: ClipboardTestKey())
    var settings = ClipboardPreferences(); settings.maximumCount = 100
    let now = Date()
    for index in 0..<60 {
        let text = String(repeating: "x", count: 10_000) + " Zażółć \(index)"
        try await repository.insert(.init(kind: .text, data: Data(text.utf8)), preferences: settings,
                                    now: now.addingTimeInterval(Double(index)))
    }
    let entries = try await repository.load(preferences: settings, now: now).entries
    let matches = try await repository.search("ZAŻÓŁĆ", entries: entries, preferences: settings, now: now, limit: 40)
    #expect(matches.map(\.id) == Array(entries.prefix(40)).map(\.id))
    let task = Task { try await repository.search("missing", entries: entries, preferences: settings, now: now, limit: 40) }
    task.cancel()
    do { _ = try await task.value; Issue.record("Cancelled clipboard search returned results") }
    catch { #expect(error is CancellationError) }
}

@Test func clipboardExpiryDeadlineTracksOldestRecordDeletionAndRetentionPreferences() async throws {
    let directory = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repo = ClipboardRepository(directory: directory, keys: ClipboardTestKey())
    var settings = ClipboardPreferences()
    settings.maximumDays = 1
    let now = Date(timeIntervalSince1970: 1_000_000)
    #expect(try await repo.nextExpiration(preferences: settings) == nil)
    let first = try await repo.insert(ClipboardContent(kind: .text, data: Data("first".utf8)), preferences: settings, now: now)
    _ = try await repo.insert(ClipboardContent(kind: .text, data: Data("second".utf8)), preferences: settings, now: now.addingTimeInterval(10))
    #expect(try await repo.nextExpiration(preferences: settings) == now.addingTimeInterval(86_400))
    let id = try #require(first.inserted?.id)
    try await repo.delete([id])
    #expect(try await repo.nextExpiration(preferences: settings) == now.addingTimeInterval(86_410))
    settings.maximumDays = 2
    #expect(try await repo.nextExpiration(preferences: settings) == now.addingTimeInterval(172_810))
    _ = try await repo.maintain(preferences: settings, now: now.addingTimeInterval(172_810))
    #expect(try await repo.nextExpiration(preferences: settings) == nil)
}

@MainActor @Test func clipboardExpiryStillRunsWhileLockedAndPollingBacksOffWithoutPermission() async throws {
    let directory = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repo = ClipboardRepository(directory: directory, keys: ClipboardTestKey())
    let mock = ClipboardMock()
    var settings = ClipboardPreferences(); settings.enabled = true; settings.maximumDays = 1
    var now = Date(timeIntervalSince1970: 1_000_000)
    _ = try await repo.insert(ClipboardContent(kind: .text, data: Data("expires".utf8)), preferences: settings, now: now)
    let service = ClipboardService(preferences: settings, pasteboard: mock, repository: repo, storageExists: true, now: { now })
    await service.start()
    #expect(service.pollingSeconds == 0.5)
    mock.access = .denied; service.poll()
    #expect(service.pollingSeconds == 5)
    mock.access = .allowed; service.poll()
    #expect(service.pollingSeconds == 0.5)
    await service.setSuspended(true)
    #expect(service.entries.isEmpty)
    #expect(try await service.nextMaintenanceDate() == now.addingTimeInterval(86_400))
    now = now.addingTimeInterval(86_400)
    await service.maintain()
    #expect(try await service.nextMaintenanceDate() == nil)
    await service.setSuspended(false)
    #expect(service.entries.isEmpty)
    service.stop()
}

@Test func clipboardCacheEvictsLeastRecentlyUsedAndRejectsOversizedPayloads() {
    var cache = ClipboardMemoryCache(limit: 10)
    let first = ClipboardMemoryCache.Key(id: UUID(), role: "payload")
    let second = ClipboardMemoryCache.Key(id: UUID(), role: "thumbnail")
    let third = ClipboardMemoryCache.Key(id: UUID(), role: "payload")
    cache.insert(Data(repeating: 1, count: 5), for: first)
    cache.insert(Data(repeating: 2, count: 5), for: second)
    #expect(cache.value(for: first) != nil)
    cache.insert(Data(repeating: 3, count: 5), for: third)
    #expect(cache.value(for: second) == nil && cache.bytes == 10)
    cache.insert(Data(repeating: 4, count: 11), for: second)
    #expect(cache.bytes == 10 && cache.value(for: second) == nil)
    cache.remove([first.id])
    #expect(cache.bytes == 5)
    cache.clear()
    #expect(cache.bytes == 0 && cache.value(for: third) == nil)
}

@Test func clipboardCompactHistorySearchesFullPayloadAndLoadsImagesOnDemand() async throws {
    let directory = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repo = ClipboardRepository(directory: directory, keys: ClipboardTestKey(), memoryLimitBytes: 1_000)
    let now = Date()
    let text = String(repeating: "x", count: 800) + "hidden-tail"
    let mutation = try await repo.insert(.init(kind: .text, data: Data(text.utf8)), preferences: .init(), now: now)
    let id = try #require(mutation.inserted?.id)
    try await repo.insert(.init(kind: .image, data: Data([1, 2]), thumbnail: Data([3, 4])),
                          preferences: .init(), now: now.addingTimeInterval(1))
    let entries = try await repo.load(preferences: .init(), now: now).entries
    #expect(entries.allSatisfy { ($0.text?.count ?? 0) <= 300 })
    #expect(await repo.cachedBytes == 0)
    let matches = try await repo.search("hidden-tail", entries: entries, preferences: .init(), now: now, limit: 40)
    #expect(matches.map(\.id) == [id] && matches.first?.text?.contains("hidden-tail") == false)
    #expect(await repo.cachedBytes == 0)
    #expect(try await repo.restore(id, preferences: .init(), now: now).data == Data(text.utf8))
    let image = try #require(entries.first { $0.record.kind == .image })
    #expect(try await repo.thumbnail(image.id) == Data([3, 4]))
    #expect(try await repo.restore(image.id, preferences: .init(), now: now).data == Data([1, 2]))
    #expect(await repo.cachedBytes <= 1_000)
    try await repo.delete([id])
    #expect(await repo.cachedBytes == 4)
    try await repo.clear()
    #expect(await repo.cachedBytes == 0)
}

@Test func clipboardLegacyPreviewRemainsReadableWithoutKeepingFullTextInHistory() async throws {
    let directory = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let key = ClipboardTestKey()
    let repo = ClipboardRepository(directory: directory, keys: key)
    let now = Date(), text = String(repeating: "a", count: 900) + "legacy-tail"
    let mutation = try await repo.insert(.init(kind: .text, data: Data(text.utf8)), preferences: .init(), now: now)
    let id = try #require(mutation.inserted?.id)
    let preview = try JSONSerialization.data(withJSONObject: ["version": 1, "text": text, "sourceIsEstimated": false])
    let sealed = try #require(AES.GCM.seal(preview, using: key.value,
                                         authenticating: ClipboardCipherFormat.v2.authenticatedData(id, role: .preview)).combined)
    try sealed.write(to: directory.appendingPathComponent("\(id.uuidString).preview2"))
    let entries = try await repo.load(preferences: .init(), now: now).entries
    #expect(entries.first?.text == String(text.prefix(300)))
    #expect(try await repo.search("legacy-tail", entries: entries, preferences: .init(), now: now, limit: 40).count == 1)
    #expect(try await repo.restore(id, preferences: .init(), now: now).data == Data(text.utf8))
}

@MainActor @Test func clipboardLockClearsCacheAndBlocksContentUntilResume() async throws {
    let directory = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repo = ClipboardRepository(directory: directory, keys: ClipboardTestKey())
    let now = Date(), text = String(repeating: "a", count: 800) + "private-tail"
    let mutation = try await repo.insert(.init(kind: .text, data: Data(text.utf8)), preferences: .init(), now: now)
    let id = try #require(mutation.inserted?.id)
    let service = ClipboardService(preferences: .init(), pasteboard: ClipboardMock(), repository: repo, storageExists: true)
    await service.start()
    #expect(await service.content(id)?.data == Data(text.utf8))
    #expect(await repo.cachedBytes > 0)
    await service.setSuspended(true)
    #expect(service.entries.isEmpty)
    #expect(await repo.cachedBytes == 0)
    #expect(await service.content(id) == nil)
    #expect(await service.thumbnail(id) == nil)
    await #expect(throws: CancellationError.self) { try await service.search("private-tail") }
    let cancelledResume = Task { await service.setSuspended(false) }
    cancelledResume.cancel()
    await cancelledResume.value
    #expect(service.suspended)
    await service.setSuspended(true)
    #expect(await repo.cachedBytes == 0)
    await service.setSuspended(false)
    #expect(try await service.search("private-tail").map(\.id) == [id])
    await service.restore(id)
    await service.clear()
    #expect(await repo.cachedBytes == 0)
    service.stop()
}

@Test func clipboardPreviewBoundsEvenOneVeryLargeGrapheme() async throws {
    let directory = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repo = ClipboardRepository(directory: directory, keys: ClipboardTestKey())
    let text = "a" + String(repeating: "\u{0301}", count: 20_000)
    let now = Date()
    let mutation = try await repo.insert(.init(kind: .text, data: Data(text.utf8)), preferences: .init(), now: now)
    let entry = try #require(mutation.inserted)
    #expect((entry.text?.utf8.count ?? 0) <= 1_203)
    #expect(try await repo.restore(entry.id, preferences: .init(), now: now).data == Data(text.utf8))
}

@Test func clipboardCancelledSearchDoesNotOpenStorageOrAccessKey() async throws {
    let directory = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = ClipboardRepository(directory: directory, keys: MissingClipboardKey())
    let task = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await repository.search("text", entries: [], preferences: .init(), now: Date(), limit: 40)
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(!FileManager.default.fileExists(atPath: directory.path))
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MM_SYSTEM_TESTS"] == "1", "Requires MM_SYSTEM_TESTS=1 and backup metadata support"))
func clipboardStorageIsExcludedFromBackup() async throws {
    let directory = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = ClipboardRepository(directory: directory, keys: ClipboardTestKey())
    _ = try await repository.load(preferences: .init(), now: Date())
    #expect(try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
}

@MainActor @Test func clipboardSearchModelRejectsStaleRequestsAndClearsPrivateResults() async throws {
    let directory = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = ClipboardRepository(directory: directory, keys: ClipboardTestKey())
    try await repository.insert(.init(kind: .text, data: Data("first result".utf8)), preferences: .init(), now: Date())
    let service = ClipboardService(preferences: .init(), pasteboard: ClipboardMock(), repository: repository, storageExists: true)
    await service.start()
    let model = ClipboardSearchModel()
    let request = ClipboardSearchModel.Request(query: "first", service: service)
    #expect(try await model.search(request, service: service).count == 1)
    #expect(model.completed == request)
    let cancelled = Task { try await model.search(request, service: service) }
    cancelled.cancel()
    await #expect(throws: CancellationError.self) { try await cancelled.value }
    #expect(model.completed == request, "An already cancelled caller must not reset a newer result")
    await service.setSuspended(true)
    #expect(model.entries(for: request, service: service).isEmpty)
    await #expect(throws: CancellationError.self) { try await model.search(request, service: service) }
    model.reset()
    #expect(model.matches.isEmpty && model.completed == nil && !model.hasPendingWork)
    service.stop()
}

@MainActor @Test func clipboardRestoreReportsFailureAndCanRetry() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString); defer { try? FileManager.default.removeItem(at: directory) }
    let repository = ClipboardRepository(directory: directory, keys: ClipboardTestKey())
    let mock = ClipboardMock()
    let service = ClipboardService(preferences: .init(), pasteboard: mock, repository: repository, storageExists: false)
    await service.start()
    mock.copy("retry me"); service.poll()
    #expect(await waitUntil { service.entries.count == 1 })
    let id = try #require(service.entries.first?.id)
    mock.writeFails = true
    #expect(await service.restore(id) == false)
    #expect(service.failure == .writeFailed && service.restoredID == nil)
    mock.writeFails = false
    #expect(await service.restore(id))
    #expect(service.failure == nil && service.restoredID == id)
    service.stop()
}

@MainActor @Test func localClipboardWriterAppliesExplicitHistoryPolicyAndReportsFailure() throws {
    var prepared = false
    var captured: [NSPasteboardItem] = []
    let writer = LocalClipboardWriter(prepare: { prepared = true }, write: { captured = $0; return true })
    try writer.writeText("synthetic IP", history: .allowCapture)
    #expect(prepared && captured.first?.string(forType: .string) == "synthetic IP")
    #expect(captured.first?.types.contains(SystemClipboardPasteboard.restoredType) == false)
    try writer.writeText("synthetic report", history: .excludeFromHistory)
    #expect(captured.first?.types.contains(SystemClipboardPasteboard.restoredType) == true)
    #expect(captured.first?.types.contains(.init("org.nspasteboard.RestoredType")) == true)
    let failing = LocalClipboardWriter(prepare: {}, write: { _ in false })
    #expect(throws: ClipboardFailure.writeFailed) { try failing.writeText("retry", history: .allowCapture) }
}

@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["MM_SYSTEM_TESTS"] == "1", "Requires MM_SYSTEM_TESTS=1 and named pasteboard access"))
func newLocalCopiesAreSavedWhileHistoryRestoresAndPausedCaptureStayExcluded() async throws {
    let board = NSPasteboard(name: .init("MacManagerTests-\(UUID().uuidString)"))
    defer { board.releaseGlobally() }
    let directory = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let key = ClipboardTestKey()
    let repository = ClipboardRepository(directory: directory, keys: key)
    let adapter = SystemClipboardPasteboard(pasteboard: board, foregroundBundleID: { nil })
    var preferences = ClipboardPreferences()
    preferences.enabled = true
    let service = ClipboardService(preferences: preferences, pasteboard: adapter, repository: repository, storageExists: false)
    await service.start()
    defer { service.stop() }

    try LocalClipboardWriter(pasteboard: board).writeText("14", history: .allowCapture)
    #expect(board.string(forType: .string) == "14")
    service.poll()
    #expect(await waitUntil { service.entries.count == 1 })
    let entry = try #require(service.entries.first)
    #expect(entry.text == "14")
    let reopened = ClipboardRepository(directory: directory, keys: key)
    #expect(try await reopened.load(preferences: preferences, now: Date()).entries.first?.text == "14")

    #expect(await service.restore(entry.id))
    guard case .skipped = adapter.capture(exclusions: []) else { Issue.record("History restore was captured again"); return }
    service.poll()
    #expect(service.entries.map(\.id) == [entry.id])

    preferences.paused = true
    await service.updatePreferences(preferences)
    try LocalClipboardWriter(pasteboard: board).writeText("15", history: .allowCapture)
    service.poll()
    #expect(board.string(forType: .string) == "15")
    #expect(service.entries.map(\.id) == [entry.id])
}

private final class RecoverableClipboardKey: ClipboardKeyProviding, @unchecked Sendable {
    private let lock = NSLock()
    private let value = SymmetricKey(size: .bits256)
    private var unavailable = false
    private var requests: [Bool] = []
    func setUnavailable(_ value: Bool) { lock.withLock { unavailable = value } }
    var creationRequests: [Bool] { lock.withLock { requests } }
    func key(createIfMissing: Bool) throws -> SymmetricKey {
        try lock.withLock {
            requests.append(createIfMissing)
            if unavailable { throw ClipboardFailure.keyUnavailable }
            return value
        }
    }
}

@MainActor @Test func clipboardTransientKeyFailurePreservesFilesAndRecoversAfterLock() async throws {
    let directory = clipboardDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let keys = RecoverableClipboardKey()
    let repository = ClipboardRepository(directory: directory, keys: keys)
    let mock = ClipboardMock()
    let service = ClipboardService(preferences: .init(), pasteboard: mock, repository: repository, storageExists: false)
    await service.start()
    mock.copy("synthetic private text"); service.poll()
    #expect(await waitUntil { service.entries.count == 1 })
    let id = try #require(service.entries.first?.id)
    let ciphertext = directory.appendingPathComponent("\(id.uuidString).payload2")
    let before = try Data(contentsOf: ciphertext)
    keys.setUnavailable(true)
    await service.setSuspended(true)
    #expect(await service.restore(id) == false)
    await service.setSuspended(false)
    #expect(service.failure == .keyUnavailable && service.entries.isEmpty)
    #expect(try Data(contentsOf: ciphertext) == before)
    keys.setUnavailable(false)
    await service.refresh()
    #expect(service.entries.first?.id == id && service.failure == nil)
    #expect(await service.restore(id))
    service.stop()
    // Reopening with fresh preferences must reuse the original key and ciphertext.
    let reopened = ClipboardRepository(directory: directory, keys: keys)
    #expect(try await reopened.restore(id, preferences: .init(), now: Date()).data == Data("synthetic private text".utf8))
    #expect(keys.creationRequests.suffix(3).allSatisfy { !$0 })
}

@Test func clipboardKeyDiagnosticsDistinguishRecoverableErrors() {
    #expect(ClipboardKeychain.readDiagnostic(errSecItemNotFound) == .keyMissing)
    #expect(ClipboardKeychain.readDiagnostic(errSecInteractionNotAllowed) == .keyTemporarilyUnavailable)
    #expect(ClipboardKeychain.readDiagnostic(errSecNotAvailable) == .keyTemporarilyUnavailable)
    #expect(ClipboardKeychain.readDiagnostic(errSecAuthFailed) == .keyAccessDenied)
    #expect(ClipboardKeychain.readDiagnostic(errSecDecode) == .keyReadFailed)
}

@Test func clipboardRejectsMalformedImagesAndInvalidUTF8() throws {
    for data in [Data(), Data("not an image".utf8), Data([0x89, 0x50, 0x4e, 0x47])] {
        #expect(throws: ClipboardFailure.self) { try ClipboardRawContent(kind: .image, data: data).normalized() }
    }
    #expect(!ClipboardContent(kind: .text, data: Data([0xff, 0xfe])).isValid)
}

@MainActor @Test func clipboardCancelledNormalizationDoesNotDecode() async {
    let task = Task { try ClipboardRawContent(kind: .image, data: Data("invalid image".utf8)).normalized() }
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
}

@Test func clipboardNormalizationKeepsFullResolutionAndBoundsPreview() throws {
    let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 640, pixelsHigh: 480,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    memset(try #require(bitmap.bitmapData), 127, bitmap.bytesPerRow * bitmap.pixelsHigh)
    let input = try #require(bitmap.representation(using: .png, properties: [:]))
    let normalized = try ClipboardRawContent(kind: .image, data: input).normalized()
    let full = try #require(CGImageSourceCreateWithData(normalized.data as CFData, nil))
    let previewData = try #require(normalized.thumbnail)
    let preview = try #require(CGImageSourceCreateWithData(previewData as CFData, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(full, 0, nil))
    let thumbnail = try #require(CGImageSourceCreateImageAtIndex(preview, 0, nil))
    #expect(image.width == 640 && image.height == 480)
    #expect(thumbnail.width <= 320 && thumbnail.height <= 320)
}

@Test func clipboardStagedImagesDoNotRequireAccessToTheReferencedFile() throws {
    let directory = clipboardDirectory()
    let closed = directory.appendingPathComponent("closed", isDirectory: true)
    try FileManager.default.createDirectory(at: closed, withIntermediateDirectories: true)
    defer {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: closed.path)
        try? FileManager.default.removeItem(at: directory)
    }
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: closed.path)
    let file = closed.appendingPathComponent("image.png")
    #expect(ClipboardStagedFile(urlString: file.absoluteString, foregroundBundleID: nil).isEligible())
}

@Test func clipboardRichTextOfflineConversion() throws {
    let rtf = Data(#"{\rtf1\ansi Hello \b world\b0}"#.utf8)
    #expect(String(data: try #require(ClipboardRichText.rtf(rtf)), encoding: .utf8) == "Hello world")
    #expect(ClipboardRichText.rtf(Data("invalid".utf8)) == nil)
    #expect(ClipboardRichText.html(Data()) == nil)
    #expect(ClipboardRichText.html(Data("<p>".utf8)) == nil)
    #expect(ClipboardRichText.html(Data("<broken".utf8)) == nil)
    #expect(ClipboardRichText.html(Data(repeating: 65, count: ClipboardRichText.maximumInputBytes + 1)) == nil)
    let html = #"<style>@import url(https://example.invalid/a); body { background: url(https://example.invalid/b) }</style><p>Hello &amp; world<img src="https://example.invalid/image"></p><script>fetch('https://example.invalid')</script>"#
    #expect(String(data: try #require(ClipboardRichText.html(Data(html.utf8))), encoding: .utf8) == "Hello & world")
}

@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["MM_SYSTEM_TESTS"] == "1", "Requires named pasteboard access"))
func clipboardRichTextCapturePrecedenceAndGuards() throws {
    let board = NSPasteboard(name: .init("MacManagerTests-\(UUID().uuidString)"))
    defer { board.releaseGlobally() }
    let adapter = SystemClipboardPasteboard(pasteboard: board, foregroundBundleID: { "test.source" })
    let rtf = Data(#"{\rtf1\ansi Rich}"#.utf8)
    let html = Data("<p>HTML</p>".utf8)
    func capture(_ values: [(NSPasteboard.PasteboardType, Data)], exclusions: Set<String> = []) -> ClipboardCapture {
        let item = NSPasteboardItem()
        for (type, data) in values { item.setData(data, forType: type) }
        board.clearContents()
        _ = board.writeObjects([item])
        return adapter.capture(exclusions: exclusions)
    }
    func text(_ result: ClipboardCapture, _ expected: String) throws {
        guard case .content(let raw) = result else { Issue.record("Expected text"); return }
        #expect(try raw.normalized().data == Data(expected.utf8))
    }
    try text(capture([(.rtf, rtf)]), "Rich")
    try text(capture([(.html, html)]), "HTML")
    try text(capture([(.rtf, rtf), (.html, html)]), "Rich")
    try text(capture([(.string, Data("Plain".utf8)), (.rtf, rtf), (.html, html)]), "Plain")
    guard case .content(let image) = capture([(.png, Data([1, 2])), (.html, html)]) else { Issue.record("Expected image"); return }
    #expect(image.kind == .image)
    guard case .skipped = capture([(.fileURL, Data("file:///tmp/example".utf8)), (.html, html)]) else { Issue.record("File URL must be excluded"); return }
    guard case .skipped = capture([(.html, html)], exclusions: ["test.source"]) else { Issue.record("Source must be excluded"); return }
    guard case .skipped = capture([(.html, html), (SystemClipboardPasteboard.restoredType, Data())]) else { Issue.record("Restored item must be excluded"); return }
    guard case .rejected(.tooLarge) = capture([(.html, Data(repeating: 65, count: ClipboardRichText.maximumInputBytes + 1))]) else { Issue.record("Oversized input must be rejected"); return }
}

@Test func clipboardRichTextHTMLKeepsAttributesAndCommentsOutOfText() throws {
    func extract(_ html: String) -> String? {
        ClipboardRichText.html(Data(html.utf8)).flatMap { String(data: $0, encoding: .utf8) }
    }
    #expect(extract(#"<p title="a > b">Visible</p>"#) == "Visible")
    #expect(extract("<p title='a > b'>Visible</p>") == "Visible")
    #expect(extract("Before<!-- > hidden text -->After") == "BeforeAfter")
    #expect(extract("Before<!-- unfinished") == nil)
    #expect(extract("<script>if (1 < 2) {}</script><p>Visible</p>") == "Visible")
    #expect(extract(#"<script>x = "<!-- <p title='";</SCRIPT ><p>Visible</p>"#) == "Visible")
    #expect(extract("<style>a::after { content: '</styles> <' }</style>Visible") == "Visible")
    #expect(extract("<script>if (1 < 2) {}<p>Hidden</p>") == nil)
    #expect(extract(#"<p title="unfinished>Hidden"#) == nil)
    #expect(extract("<p>Za&#380;&#243;&#322;&#263; &lt; &gt; &#x1F600;</p>") == "Zażółć < > 😀")
    #expect(ClipboardRichText.rtf(Data(repeating: 65, count: ClipboardRichText.maximumInputBytes + 1)) == nil)
}

@MainActor @Test func clipboardPollingRecoversFromTransientStorageFailure() async {
    let directory = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let keys = RecoverableClipboardKey()
    let repository = ClipboardRepository(directory: directory, keys: keys)
    let mock = ClipboardMock()
    let service = ClipboardService(preferences: .init(), pasteboard: mock, repository: repository, storageExists: false)
    defer { service.stop() }

    keys.setUnavailable(true)
    await service.start()
    #expect(service.failure == .keyUnavailable)
    await service.retryCaptureStorage()
    #expect(service.failure == .keyUnavailable && service.pollingSeconds == 5)
    keys.setUnavailable(false)
    await service.retryCaptureStorage()
    #expect(service.failure == nil && service.pollingSeconds == 0.5)
    mock.copy("captured after recovery")
    service.poll()
    #expect(await waitUntil { service.entries.first?.text == "captured after recovery" })
}

@Test func boundedPNGDistinguishesAnOutputBudgetFromAnInvalidImage() throws {
    let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    let image = try #require(bitmap.cgImage)
    let full = try ImageThumbnail.encodeBoundedPNG(image, maximumBytes: 1_000)
    #expect(try ImageThumbnail.encodeBoundedPNG(image, maximumBytes: full.count) == full)
    #expect(throws: ImageThumbnail.EncodingFailure.exceedsBudget) {
        try ImageThumbnail.encodeBoundedPNG(image, maximumBytes: full.count - 1)
    }
}

@MainActor @Test func clipboardDeletePublishesCommitWhenPayloadCleanupNeedsRetry() async throws {
    let directory = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = ClipboardRepository(directory: directory, keys: ClipboardTestKey())
    let mock = ClipboardMock()
    let service = ClipboardService(preferences: .init(), pasteboard: mock, repository: repository, storageExists: false)
    defer { service.stop() }
    await service.start()
    mock.copy("delete even when cleanup fails")
    service.poll()
    #expect(await waitUntil { service.entries.count == 1 })

    let id = try #require(service.entries.first?.id)
    let file = directory.appendingPathComponent(id.uuidString + ".payload2")
    try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: file.path)
    defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file.path) }
    await service.delete(id)
    #expect(service.entries.isEmpty && service.failure == nil)
    #expect(FileManager.default.fileExists(atPath: file.path))
    #expect(try await service.nextMaintenanceDate() == .distantPast)
    try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file.path)
    await service.maintain()
    #expect(!FileManager.default.fileExists(atPath: file.path))
    #expect(try await service.nextMaintenanceDate() == nil)
}

@MainActor @Test func clipboardWriteFailureStaysSlowUntilAWriteSucceeds() async throws {
    let directory = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = ClipboardRepository(directory: directory, keys: ClipboardTestKey())
    let mock = ClipboardMock()
    let service = ClipboardService(preferences: .init(), pasteboard: mock, repository: repository, storageExists: false)
    defer { service.stop() }
    await service.start()
    try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: directory.path)
    defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: directory.path) }

    mock.copy("cannot write"); service.poll()
    #expect(await waitUntil { service.failure == .storage })
    await service.retryCaptureStorage()
    await service.refresh()
    #expect(service.status == .unavailable && service.pollingSeconds == 5)

    try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: directory.path)
    mock.copy("can write again"); service.poll()
    #expect(await waitUntil { service.entries.first?.text == "can write again" })
    #expect(service.status == .recording && service.pollingSeconds == 0.5)
}

@Test func clipboardPreviewSplitMidScalarKeepsFullTextSearch() async throws {
    let directory = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = ClipboardRepository(directory: directory, keys: ClipboardTestKey())
    let text = "a" + String(repeating: "\u{0301}", count: 599) + "雪"
    let now = Date()
    try await repository.insert(.init(kind: .text, data: Data(text.utf8)), preferences: .init(), now: now)
    let entries = try await repository.load(preferences: .init(), now: now).entries
    let entry = try #require(entries.first)
    #expect(!entry.hasCompleteText)
    #expect(try await repository.search("雪", entries: entries, preferences: .init(), now: now, limit: 1) == entries)
}

@MainActor @Test(arguments: [false, true])
func clipboardDeletingAnEntryKeepsACopyMadeJustBefore(captureStarted: Bool) async throws {
    let directory = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = ClipboardRepository(directory: directory, keys: ClipboardTestKey())
    let mock = ClipboardMock()
    let service = ClipboardService(preferences: .init(), pasteboard: mock, repository: repository, storageExists: false)
    defer { service.stop() }
    await service.start()
    mock.copy("old")
    service.poll()
    #expect(await waitUntil { service.entries.count == 1 })
    let id = try #require(service.entries.first?.id)

    mock.copy("fresh")
    if captureStarted { service.poll() }
    await service.delete(id)
    service.poll()
    #expect(await waitUntil { service.entries.map(\.text) == ["fresh"] })
}

@MainActor @Test func clipboardDeletingFromAFullHistoryDoesNotEvictAnotherEntryForAPendingCopy() async throws {
    let directory = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = ClipboardRepository(directory: directory, keys: ClipboardTestKey())
    var settings = ClipboardPreferences(); settings.maximumCount = 2
    let mock = ClipboardMock()
    let service = ClipboardService(preferences: settings, pasteboard: mock, repository: repository, storageExists: false)
    defer { service.stop() }
    await service.start()
    for (index, text) in ["oldest", "selected"].enumerated() {
        mock.copy(text); service.poll()
        #expect(await waitUntil { service.entries.count == index + 1 })
    }
    let id = try #require(service.entries.first { $0.text == "selected" }?.id)

    mock.copy("fresh"); service.poll()
    await service.delete(id)
    #expect(service.entries.map(\.text) == ["fresh", "oldest"])
    await service.refresh()
    #expect(service.entries.map(\.text) == ["fresh", "oldest"])
}

@MainActor @Test(arguments: [false, true])
func clipboardDeletionSurvivesALockWhileACaptureIsPending(resumesImmediately: Bool) async throws {
    let directory = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = ClipboardRepository(directory: directory, keys: ClipboardTestKey())
    let mock = ClipboardMock()
    let service = ClipboardService(preferences: .init(), pasteboard: mock, repository: repository, storageExists: false)
    defer { service.stop() }
    await service.start()
    for (index, text) in ["kept", "selected"].enumerated() {
        mock.copy(text); service.poll()
        #expect(await waitUntil { service.entries.count == index + 1 })
    }
    let id = try #require(service.entries.first { $0.text == "selected" }?.id)

    mock.copy("fresh"); service.poll()
    // The deletion starts first and waits for the capture; the lock then cancels that capture.
    let deletion = Task { await service.delete(id) }
    let lock = Task { service.suspend() }
    await lock.value
    if resumesImmediately { await service.setSuspended(false) }
    await deletion.value
    if !resumesImmediately { await service.setSuspended(false) }
    #expect(!service.suspended)
    #expect(!service.entries.contains { $0.id == id })
    #expect(service.entries.contains { $0.text == "kept" })
    let stored = try await repository.load(preferences: .init(), now: Date())
    #expect(!stored.entries.contains { $0.id == id })
}

@Test func clipboardColorValueParsesPrefixedAndBareSixDigitHex() throws {
    let bare = try #require(ClipboardColorValue(text: "1E293B"))
    #expect(bare.hex == "#1E293B")
    #expect(abs(bare.red - 0x1E / 255.0) < 0.0001)
    #expect(abs(bare.green - 0x29 / 255.0) < 0.0001)
    #expect(abs(bare.blue - 0x3B / 255.0) < 0.0001)
    #expect(bare.alpha == 1.0)

    let lowerBare = try #require(ClipboardColorValue(text: "  ff6600 \n"))
    #expect(lowerBare.hex == "#FF6600")

    #expect(ClipboardColorValue(text: "#abc")?.hex == "#AABBCC")
    #expect(ClipboardColorValue(text: "#f008")?.hex == "#FF000088")
    #expect(ClipboardColorValue(text: "#00ff88")?.hex == "#00FF88")
    #expect(ClipboardColorValue(text: "#11223380")?.hex == "#11223380")

    for rejected in ["", "fff", "ffff", "12345", "1234567", "12345678", "#12", "#12345", "#1234567", "#123456789", "GGGGGG", "hello!", "123456 789", String(repeating: "a", count: 40)] {
        #expect(ClipboardColorValue(text: rejected) == nil, "Should reject: \(rejected)")
    }
}

@MainActor @Test func clipboardSequentialRestoresDoNotRecaptureOrRace() async throws {
    let directory = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = ClipboardRepository(directory: directory, keys: ClipboardTestKey())
    let mock = ClipboardMock()
    var settings = ClipboardPreferences(); settings.enabled = true
    let service = ClipboardService(preferences: settings, pasteboard: mock, repository: repository, storageExists: false)
    defer { service.stop() }
    await service.start()

    for (index, text) in ["first-item", "second-item"].enumerated() {
        mock.copy(text); service.poll()
        #expect(await waitUntil { service.entries.count == index + 1 })
    }
    let firstID = try #require(service.entries.first { $0.text == "first-item" }?.id)
    let secondID = try #require(service.entries.first { $0.text == "second-item" }?.id)
    let capturesBefore = mock.captures

    #expect(await service.restore(firstID))
    service.poll()
    #expect(await service.restore(secondID))
    service.poll()

    #expect(service.restoredID == secondID)
    #expect(mock.restored == Data("second-item".utf8))
    #expect(mock.captures == capturesBefore)
    #expect(service.entries.count == 2)
}

@MainActor @Test func clipboardLatestOverlappingRestoreWins() async throws {
    let directory = clipboardDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = ClipboardRepository(directory: directory, keys: ClipboardTestKey())
    let mock = ClipboardMock()
    var settings = ClipboardPreferences(); settings.enabled = true
    let service = ClipboardService(preferences: settings, pasteboard: mock, repository: repository, storageExists: false)
    defer { service.stop() }
    await service.start()
    for (index, text) in ["older", "newer"].enumerated() {
        mock.copy(text); service.poll()
        #expect(await waitUntil { service.entries.count == index + 1 })
    }
    let older = try #require(service.entries.first { $0.text == "older" }?.id)
    let newer = try #require(service.entries.first { $0.text == "newer" }?.id)
    let changesBefore = mock.changeCount

    // Main-actor tasks start in creation order, so both requests are pending on the repository.
    let first = Task { @MainActor in await service.restore(older) }
    let second = Task { @MainActor in await service.restore(newer) }
    let results = (await first.value, await second.value)

    #expect(results == (false, true))
    #expect(mock.restored == Data("newer".utf8))
    #expect(mock.changeCount == changesBefore + 1)
    #expect(service.restoredID == newer)
}
