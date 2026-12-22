// Adapted from Tinycast CalcSplit.swift at 2008ba93c114a594c20b5d72d3ffae8a2a26c0a6, Copyright (C) 2026 Abue Ammar.
// AGPL-3.0-or-later; used under AGPL-3.0.
import Foundation

enum CalcSplit {
    static func evaluate(_ tokens: [CalcToken], query: String, rates: CurrencyRates?, region: String?) -> CalcResult? {
        guard let marker = tokens.firstIndex(of: .ident("split")) else { return nil }
        var tail: ArraySlice<CalcToken>
        let source: [CalcToken]
        if marker == 0 {
            guard let between = tokens.firstIndex(of: .ident("between")), between > 1 else { return nil }
            source = Array(tokens[1..<between])
            tail = tokens[(between + 1)...]
        } else {
            source = Array(tokens[..<marker])
            tail = tokens[(marker + 1)...]
        }
        guard case .number(let count) = tail.first,
            count.rounded() == count, (1...10_000).contains(count)
        else { return nil }
        tail.removeFirst()
        if tail.first == .ident("ways") || tail.first == .ident("people") { tail.removeFirst() }
        if !tail.isEmpty, tail.first != .ident("to"), tail.first != .ident("rounded"), tail.first != .ident("as") { return nil }
        let end = CalcQuantity.conversionTarget(source, from: 0, to: source.count)?.start ?? source.count
        let divided = [.op(.open)] + source[..<end] + [.op(.close), .op(.divide), .number(count)] + source[end...]
        let result = tail.isEmpty
            ? CalcQuantity.evaluate(divided, query: query, rates: rates, region: region, preserveStandaloneUnit: true)
            : (CalcRounding.evaluate(divided + tail, query: query, rates: rates)
                ?? CalcQuantity.evaluate(divided + tail, query: query, rates: rates, region: region, preserveStandaloneUnit: true))
        guard let result,
            case .value = result.payload
        else { return nil }
        return CalcResult(expression: query, sourceBadge: result.sourceBadge,
                          targetBadge: "Per Person", payload: result.payload)
    }
}
