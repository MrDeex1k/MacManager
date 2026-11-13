import AppKit
import Foundation

// HTML is deliberately parsed as text, never imported by WebKit. Tags and
// attributes are discarded; script and style contents are omitted. This keeps
// external images, stylesheets, imports and links entirely offline. It is not
// a browser-grade HTML renderer and supports UTF-8 and common entities only.
enum ClipboardRichText {
    static let maximumInputBytes = 256 * 1024

    static func rtf(_ data: Data) -> Data? {
        guard !data.isEmpty, data.count <= maximumInputBytes,
              data.starts(with: Data("{\\rtf".utf8)),
              let value = try? NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil)
        else { return nil }
        return valid(value.string)
    }

    static func html(_ data: Data) -> Data? {
        guard !data.isEmpty, data.count <= maximumInputBytes,
              let html = String(data: data, encoding: .utf8) else { return nil }
        var result = ""
        var index = html.startIndex
        var suppressed: String?
        while index < html.endIndex {
            if html[index] == "<" {
                if html[index...].hasPrefix("<!--") {
                    guard let end = html[index...].range(of: "-->") else { return nil }
                    index = end.upperBound
                    continue
                }
                guard let end = tagEnd(in: html, after: index) else { return nil }
                let raw = html[html.index(after: index)..<end].trimmingCharacters(in: .whitespacesAndNewlines)
                let closing = raw.hasPrefix("/")
                let name = raw.drop(while: { $0 == "/" }).prefix(while: { $0.isLetter || $0.isNumber }).lowercased()
                if name == "script" || name == "style" {
                    if closing && suppressed == name { suppressed = nil }
                    else if !closing && suppressed == nil { suppressed = name }
                } else if suppressed == nil && (name == "br" || (closing && ["p", "div", "li", "tr"].contains(name))) {
                    result.append("\n")
                }
                index = html.index(after: end)
            } else if suppressed != nil {
                index = html.index(after: index)
            } else if html[index] == "&", let end = html[index...].prefix(12).firstIndex(of: ";") {
                let entity = String(html[html.index(after: index)..<end])
                if let decoded = decodeEntity(entity) {
                    result.append(decoded)
                    index = html.index(after: end)
                } else {
                    result.append("&")
                    index = html.index(after: index)
                }
            } else {
                result.append(html[index])
                index = html.index(after: index)
            }
        }
        guard suppressed == nil else { return nil }
        return valid(result.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// A greater-than sign inside a quoted attribute does not end its tag.
    private static func tagEnd(in html: String, after start: String.Index) -> String.Index? {
        var quote: Character?
        var index = html.index(after: start)
        while index < html.endIndex {
            let character = html[index]
            if let current = quote {
                if character == current { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == ">" {
                return index
            }
            index = html.index(after: index)
        }
        return nil
    }

    private static func decodeEntity(_ entity: String) -> String? {
        let named = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{00a0}"]
        if let value = named[entity] { return value }
        guard entity.hasPrefix("#") else { return nil }
        let number = entity.dropFirst()
        let value = number.hasPrefix("x") || number.hasPrefix("X")
            ? UInt32(number.dropFirst(), radix: 16) : UInt32(number, radix: 10)
        guard let value, let scalar = UnicodeScalar(value), value != 0 else { return nil }
        return String(scalar)
    }

    private static func valid(_ string: String) -> Data? {
        guard !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let data = Data(string.utf8)
        return data.count <= ClipboardContent.maximumTextBytes ? data : nil
    }
}
