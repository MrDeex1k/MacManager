// Adapted from Tinycast CalcQuestion.swift and CalcStatistics.swift at 6bf543fc6e2d7b4ef00726fcc4c492e471d116e6.
// Copyright (C) 2026 Abue Ammar. AGPL-3.0-or-later; used under AGPL-3.0.
import Foundation

enum CalcLanguage {
    static func statisticBadge(_ name: String) -> String? {
        ["median": "Median", "count": "Count", "stddev": "Standard Deviation", "samplestddev": "Sample Standard Deviation"][name]
    }
    static func unwrap(_ query: String) -> String {
        let lower = query.lowercased()
        for prefix in ["what is ", "calculate "] where lower.hasPrefix(prefix) {
            return String(query.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        }
        return query
    }

    static func normalize(_ source: [CalcToken]) -> [CalcToken] {
        var tokens = source
        if tokens.first == .ident("convert"), tokens.contains(.ident("into")) {
            tokens.removeFirst()
            tokens = tokens.map { $0 == .ident("into") ? .ident("to") : $0 }
        }
        var result: [CalcToken] = []
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            if !result.isEmpty, case .ident(let word) = token {
                let op: CalcOperator?
                switch word {
                case "plus": op = .add
                case "minus": op = .subtract
                case "times": op = .multiply
                case "per": op = .divide
                case "divided", "multiplied":
                    if index + 1 < tokens.count, tokens[index + 1] == .ident("by") {
                        op = word == "divided" ? .divide : .multiply
                        index += 1
                    } else { op = nil }
                default: op = nil
                }
                if let op { result.append(.op(op)); index += 1; continue }
            }
            result.append(token)
            index += 1
        }
        return result
    }

    private static let statisticHeads: [([CalcToken], String)] = [
        ([.ident("median"), .ident("of")], "median"),
        ([.ident("count"), .ident("of")], "count"),
        ([.ident("standard"), .ident("deviation"), .ident("of")], "stddev"),
        ([.ident("sample"), .ident("standard"), .ident("deviation"), .ident("of")], "samplestddev")
    ]

    /// `median of 1,3,2` lists its values the way `median(1,3,2)` does.
    static func startsStatistics(_ tokens: [CalcToken]) -> Bool {
        statisticHeads.contains { tokens.starts(with: $0.0) }
    }

    static func statistics(_ tokens: [CalcToken], query: String, rates: CurrencyRates?, region: String?) -> CalcResult? {
        guard let (head, name) = statisticHeads.first(where: { tokens.starts(with: $0.0) }) else { return nil }
        var list = Array(tokens.dropFirst(head.count))
        var depth = 0
        for index in list.indices {
            if list[index] == .op(.open) { depth += 1 }
            if list[index] == .op(.close) { depth -= 1 }
            if depth == 0, list[index] == .ident("and") { list[index] = .comma }
        }
        guard !list.isEmpty else { return nil }
        let call: [CalcToken] = [.ident(name), .op(.open)] + list + [.op(.close)]
        guard let result = CalcQuantity.evaluate(call, query: query, rates: rates, region: region, preserveStandaloneUnit: true) else { return nil }
        let badge = statisticBadge(name)
        return CalcResult(expression: query, sourceBadge: result.sourceBadge, targetBadge: badge, payload: result.payload)
    }
}
