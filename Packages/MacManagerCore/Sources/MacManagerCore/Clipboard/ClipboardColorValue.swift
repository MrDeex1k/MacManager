// Adapted hex color parsing inspired by Tinycast 9b36e135d2.
// Copyright (C) 2026 Abue Ammar. AGPL-3.0-or-later; used under version 3.
// Modified 2026-12-22: allocation-free fast rejection, bare 6-digit RRGGBB support, normalized sRGB.
import Foundation

public struct ClipboardColorValue: Equatable, Hashable, Sendable {
    public let red: Double
    public let green: Double
    public let blue: Double
    public let alpha: Double
    public let hex: String

    private static let maximumInputBytes = 32

    public init?(text: String) {
        let utf8 = text.utf8
        // Fast rejection before any trimming or string allocation.
        guard utf8.count <= Self.maximumInputBytes, utf8.count >= 4 else { return nil }

        var start = utf8.startIndex
        var end = utf8.endIndex
        while start < end, Self.isASCIIWhitespace(utf8[start]) {
            start = utf8.index(after: start)
        }
        while end > start, Self.isASCIIWhitespace(utf8[utf8.index(before: end)]) {
            end = utf8.index(before: end)
        }

        let trimmedCount = utf8.distance(from: start, to: end)
        guard trimmedCount >= 4, trimmedCount <= 9 else { return nil }

        let hasHash = utf8[start] == UInt8(ascii: "#")
        let digitsStart = hasHash ? utf8.index(after: start) : start
        let digitCount = hasHash ? trimmedCount - 1 : trimmedCount

        // With '#': #rgb, #rgba, #rrggbb, #rrggbbaa.
        // Without '#': strictly 6-digit rrggbb.
        if hasHash {
            guard digitCount == 3 || digitCount == 4 || digitCount == 6 || digitCount == 8 else { return nil }
        } else {
            guard digitCount == 6 else { return nil }
        }

        var nibbles = (UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0))
        var index = digitsStart
        var parsedCount = 0
        while index < end {
            guard let value = Self.hexDigitValue(utf8[index]) else { return nil }
            switch parsedCount {
            case 0: nibbles.0 = value
            case 1: nibbles.1 = value
            case 2: nibbles.2 = value
            case 3: nibbles.3 = value
            case 4: nibbles.4 = value
            case 5: nibbles.5 = value
            case 6: nibbles.6 = value
            case 7: nibbles.7 = value
            default: return nil
            }
            parsedCount += 1
            index = utf8.index(after: index)
        }

        let r: UInt8
        let g: UInt8
        let b: UInt8
        let a: UInt8
        let includeAlpha: Bool

        switch digitCount {
        case 3:
            r = (nibbles.0 << 4) | nibbles.0
            g = (nibbles.1 << 4) | nibbles.1
            b = (nibbles.2 << 4) | nibbles.2
            a = 255
            includeAlpha = false
        case 4:
            r = (nibbles.0 << 4) | nibbles.0
            g = (nibbles.1 << 4) | nibbles.1
            b = (nibbles.2 << 4) | nibbles.2
            a = (nibbles.3 << 4) | nibbles.3
            includeAlpha = true
        case 6:
            r = (nibbles.0 << 4) | nibbles.1
            g = (nibbles.2 << 4) | nibbles.3
            b = (nibbles.4 << 4) | nibbles.5
            a = 255
            includeAlpha = false
        case 8:
            r = (nibbles.0 << 4) | nibbles.1
            g = (nibbles.2 << 4) | nibbles.3
            b = (nibbles.4 << 4) | nibbles.5
            a = (nibbles.6 << 4) | nibbles.7
            includeAlpha = true
        default:
            return nil
        }

        red = Double(r) / 255.0
        green = Double(g) / 255.0
        blue = Double(b) / 255.0
        alpha = Double(a) / 255.0
        if includeAlpha {
            hex = String(format: "#%02X%02X%02X%02X", r, g, b, a)
        } else {
            hex = String(format: "#%02X%02X%02X", r, g, b)
        }
    }

    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    private static func hexDigitValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
        default: nil
        }
    }
}
