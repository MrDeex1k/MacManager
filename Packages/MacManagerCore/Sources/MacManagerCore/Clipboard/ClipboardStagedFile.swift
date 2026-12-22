import Foundation
import Darwin

// Staged-container image handling inspired by Tinycast d153da1570, Copyright (C) 2026 Abue Ammar.
// AGPL-3.0-or-later; used under AGPL-3.0.
// Classification runs with image normalization off the main actor. It never opens the file.
struct ClipboardStagedFile: Sendable {
    struct Skipped: Error {}
    let urlString: String
    let foregroundBundleID: String?

    func isEligible() -> Bool {
        guard urlString.utf8.count <= 8192, let url = URL(string: urlString), url.isFileURL,
              url.host == nil || url.host == "" || url.host == "localhost",
              url.query == nil, url.fragment == nil else { return false }
        let path = url.standardizedFileURL
        var roots = ["/tmp", "/var/tmp", "/var/folders", "/private/tmp", "/private/var/tmp", "/private/var/folders"]
        let home = FileManager.default.homeDirectoryForCurrentUser
        roots.append(home.appendingPathComponent("Library/Caches").path)
        if let id = foregroundBundleID, validBundleID(id) {
            roots.append(home.appendingPathComponent("Library/Containers", isDirectory: true).appendingPathComponent(id).path)
        }
        // Check path boundaries before and after resolving accessible symlinks.
        // Closed app containers are classified through their accessible ancestors:
        // only the already-copied pixels are consumed, never the referenced file.
        return roots.contains { root in
            let base = URL(fileURLWithPath: root, isDirectory: true).standardizedFileURL
            guard contains(path, in: base) else { return false }
            guard let resolvedPath = canonical(path), let resolvedBase = canonical(base) else { return false }
            return contains(resolvedPath, in: resolvedBase)
        }
    }

    private func canonical(_ url: URL) -> URL? {
        var current = url.standardizedFileURL
        var suffix: [String] = []
        // Resolve the nearest existing ancestor too: Foundation's URL resolver may
        // leave symlinks unresolved when the final staged file has disappeared.
        for _ in 0..<128 {
            if let pointer = realpath(current.path, nil) {
                defer { free(pointer) }
                var result = URL(fileURLWithPath: String(cString: pointer))
                for component in suffix.reversed() { result.appendPathComponent(component) }
                return result
            }
            guard [ENOENT, EACCES, EPERM].contains(errno), current.path != "/" else { return nil }
            suffix.append(current.lastPathComponent)
            current.deleteLastPathComponent()
        }
        return nil
    }

    private func contains(_ path: URL, in root: URL) -> Bool {
        let components = path.pathComponents, prefix = root.pathComponents
        return components.count > prefix.count && components.starts(with: prefix)
    }

    private func validBundleID(_ id: String) -> Bool {
        guard id.utf8.count <= 255, id.contains(".") else { return false }
        return id.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { part in
            !part.isEmpty && part.utf8.allSatisfy { byte in
                (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122) || (byte >= 48 && byte <= 57) || byte == 45
            }
        }
    }
}
