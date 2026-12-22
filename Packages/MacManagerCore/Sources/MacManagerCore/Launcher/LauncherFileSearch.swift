// Adapted from Tinycast FileSearchService/Query, Copyright (C) 2026 Abue Ammar.
// AGPL-3.0-or-later; used under AGPL-3.0. Source: c5cff8cbb9b7e12ac75c058da9573045c76029b7.
// Modified 2026-09-23: explicit roots only, serial bounded queries, no recent-file history.
// Modified 2026-10-03: asynchronous gathering with cancellation and a bounded timeout.
// Modified 2026-12-21: rank gathered names before applying the result limit.
import CoreServices
import Foundation

public enum LauncherFileFilter: String, CaseIterable, Sendable {
    case all, folders, documents, images
    var clause: String? {
        switch self {
        case .all: nil
        case .folders: "kMDItemContentTypeTree == 'public.folder'"
        case .documents: "(kMDItemContentTypeTree == 'public.text' || kMDItemContentTypeTree == 'com.adobe.pdf' || kMDItemContentTypeTree == 'public.composite-content')"
        case .images: "kMDItemContentTypeTree == 'public.image'"
        }
    }
}

public actor LauncherFileSearch {
    public init() {}
    public static func expression(_ text: String, filter: LauncherFileFilter) -> String? {
        let terms = text.prefix(256).split(whereSeparator: \.isWhitespace)
        guard !terms.isEmpty else { return nil }
        var clauses = terms.map { term in
            let literal = term.reduce(into: "") { result, c in
                if "\\\"*?".contains(c) { result.append("\\") }
                result.append(c)
            }
            return "kMDItemFSName == \"*\(literal)*\"cd"
        }
        if let clause = filter.clause { clauses.append(clause) }
        return clauses.joined(separator: " && ")
    }
    /// Requires file URLs and checks containment after normalizing paths and resolving symlinks.
    public static func isWithinRoots(_ url: URL, roots: [URL]) -> Bool {
        guard url.isFileURL else { return false }
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        return roots.contains {
            guard $0.isFileURL else { return false }
            let root = $0.standardizedFileURL.resolvingSymlinksInPath().path
            return path == root || path.hasPrefix(root == "/" ? "/" : root + "/")
        }
    }
    /// Orders file names by match quality. The base name counts on its own, so "report" matches
    /// "report.pdf" exactly. Names holding only separated terms follow whole-phrase matches.
    static func rankedIndices(of names: [String], query: String) -> [Int] {
        let query = FuzzyMatch.Query(query.split(whereSeparator: \.isWhitespace).joined(separator: " "))
        func score(_ name: String) -> Int {
            [name, (name as NSString).deletingPathExtension].compactMap { candidate in
                FuzzyMatch.match(query, candidate: candidate).flatMap { $0.tier.isLiteral ? $0.score : nil }
            }.max() ?? 0
        }
        let scores = names.map(score)
        return names.indices.sorted {
            if scores[$0] != scores[$1] { return scores[$0] > scores[$1] }
            let order = names[$0].localizedStandardCompare(names[$1])
            return order == .orderedSame ? $0 < $1 : order == .orderedAscending
        }
    }
    public func search(_ text: String, roots: [URL], filter: LauncherFileFilter) async throws -> [LauncherEntry] {
        try Task.checkCancellation()
        let roots = roots.filter { $0.isFileURL }.map { $0.standardizedFileURL.resolvingSymlinksInPath() }
        guard !roots.isEmpty, text.trimmingCharacters(in: .whitespacesAndNewlines).count >= 2,
              let expression = Self.expression(text, filter: filter) else { return [] }
        let operation = SpotlightSearchOperation(text: text, expression: expression, roots: roots)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await operation.value()
        } onCancel: {
            operation.cancel()
        }
    }
}

/// All query/continuation state belongs to the serial queue. Spotlight gathers asynchronously,
/// leaving the queue free to stop the query immediately when the caller cancels.
private final class SpotlightSearchOperation: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.macmanager.launcher-spotlight", qos: .userInitiated)
    /// Only names are read for every candidate; paths are resolved until the result limit.
    private static let candidateLimit = 1_000
    private let text: String
    private let expression: String
    private let roots: [URL]
    private var query: MDQuery?
    private var continuation: CheckedContinuation<[LauncherEntry], any Error>?
    private var cancelled = false

    init(text: String, expression: String, roots: [URL]) {
        self.text = text; self.expression = expression; self.roots = roots
    }

    func value() async throws -> [LauncherEntry] {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard !cancelled else { continuation.resume(throwing: CancellationError()); return }
                self.continuation = continuation
                guard let query = MDQueryCreate(nil, expression as CFString, nil, [kMDItemFSName] as CFArray) else {
                    finish(.failure(CocoaError(.fileReadUnknown))); return
                }
                self.query = query
                MDQuerySetSearchScope(query, roots as CFArray, 0)
                MDQuerySetMaxCount(query, Self.candidateLimit)
                MDQuerySetDispatchQueue(query, queue)
                CFNotificationCenterAddObserver(CFNotificationCenterGetLocalCenter(),
                    Unmanaged.passUnretained(self).toOpaque(), Self.didFinish,
                    kMDQueryDidFinishNotification, Unmanaged.passUnretained(query).toOpaque(), .deliverImmediately)
                guard MDQueryExecute(query, 0) else {
                    finish(.failure(CocoaError(.fileReadUnknown))); return
                }
                queue.asyncAfter(deadline: .now() + 5) { [weak self] in
                    self?.finish(.failure(CocoaError(.fileReadUnknown)))
                }
            }
        }
    }

    func cancel() {
        queue.async { [self] in
            cancelled = true
            finish(.failure(CancellationError()))
        }
    }

    private static let didFinish: CFNotificationCallback = { _, observer, _, _, _ in
        guard let observer else { return }
        let operation = Unmanaged<SpotlightSearchOperation>.fromOpaque(observer).takeUnretainedValue()
        // Always enqueue to avoid stopping/releasing the query inside its notification callback.
        operation.queue.async { operation.collect() }
    }

    private func collect() {
        guard let query, continuation != nil else { return }
        var results: [LauncherEntry] = []
        let paths = roots.map(\.path)
        let names = (0..<min(MDQueryGetResultCount(query), Self.candidateLimit)).map { index in
            MDQueryGetAttributeValueOfResultAtIndex(query, kMDItemFSName, index).map {
                Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String
            } ?? ""
        }
        for index in LauncherFileSearch.rankedIndices(of: names, query: text) {
            guard let raw = MDQueryGetResultAtIndex(query, index) else { continue }
            let item = Unmanaged<MDItem>.fromOpaque(raw).takeUnretainedValue()
            guard let path = MDItemCopyAttribute(item, kMDItemPath) as? String else { continue }
            let url = URL(fileURLWithPath: path)
            let resolved = url.standardizedFileURL.resolvingSymlinksInPath().path
            guard paths.contains(where: { resolved == $0 || resolved.hasPrefix($0 == "/" ? "/" : $0 + "/") }),
                  !url.pathComponents.contains(where: { $0.hasPrefix(".") || $0.lowercased().hasSuffix(".app") }),
                  FileManager.default.fileExists(atPath: resolved) else { continue }
            let directory = (MDItemCopyAttribute(item, kMDItemContentType) as? String) == "public.folder"
            results.append(LauncherEntry(id: "file:" + path, title: url.lastPathComponent,
                subtitle: url.deletingLastPathComponent().path, symbol: directory ? "folder" : "doc", action: .file(url)))
            if results.count == 20 { break }
        }
        finish(.success(results))
    }

    private func finish(_ result: Result<[LauncherEntry], any Error>) {
        guard let continuation else { return }
        self.continuation = nil
        if let query {
            CFNotificationCenterRemoveObserver(CFNotificationCenterGetLocalCenter(),
                Unmanaged.passUnretained(self).toOpaque(), CFNotificationName(kMDQueryDidFinishNotification),
                Unmanaged.passUnretained(query).toOpaque())
            MDQueryStop(query)
            self.query = nil
        }
        continuation.resume(with: result)
    }
}
