// Adapted from Tinycast CalcMixedUnits.swift at 6bf543fc6e2d7b4ef00726fcc4c492e471d116e6.
// Copyright (C) 2026 Abue Ammar. AGPL-3.0-or-later; used under AGPL-3.0.
import Foundation

enum CalcMixedUnits {
    static func evaluate(_ tokens: [CalcToken], query: String, rates: CurrencyRates?) -> CalcResult? {
        guard let connector = tokens.lastIndex(of: .ident("to")), connector > 0 else { return nil }
        var target = Array(tokens[(connector + 1)...])
        if target.count == 3, target[1] == .ident("and") || target[1] == .op(.add) { target.remove(at: 1) }
        guard target.count == 2, case .ident(let first) = target[0], case .ident(let second) = target[1],
            let a = CalcUnits.byName[first], let b = CalcUnits.byName[second],
            a.category == b.category, a.factor != b.factor,
            a.category == .length || a.category == .weight else { return nil }
        let big = a.factor > b.factor ? a : b, small = a.factor > b.factor ? b : a
        var parser = CalcExpressionParser(tokens: Array(tokens[..<connector]), rates: rates)
        guard let value = parser.parse(), case .unit(let unit) = value.kind, unit.category == big.category else { return nil }
        let ratio = big.factor / small.factor
        let total = abs(value.amount) * unit.factor / small.factor
        guard total.isFinite else { return nil }
        var whole = (total / ratio).rounded(.down)
        var remainder = total - whole * ratio
        if let shown = Double(CalcFormatter.copyText(remainder)), shown >= ratio * (1 - 1e-12) {
            whole += 1
            remainder = 0
        }
        let sign = value.amount < 0 ? "-" : ""
        let firstPart = whole == 0 ? "" : "\(CalcFormatter.copyText(whole)) \(big.symbol)"
        let secondPart = remainder == 0 && whole != 0 ? "" : "\(CalcFormatter.copyText(remainder)) \(small.symbol)"
        let text = sign + [firstPart, secondPart].filter { !$0.isEmpty }.joined(separator: " ")
        return CalcResult(expression: query, sourceBadge: unit.name, targetBadge: "Mixed Units",
                          payload: .value(display: text, copyText: text))
    }

    static func calendarSpan(_ raw: String, now: Date, calendar: Calendar) -> CalcResult? {
        let query = raw.lowercased()
        let suffix = " to years and months"
        guard query.hasPrefix("between "), query.hasSuffix(suffix) else { return nil }
        let middle = query.dropFirst("between ".count).dropLast(suffix.count)
        let parts = middle.components(separatedBy: " and ")
        guard parts.count == 2, let start = CalcDateTime.day(parts[0], now: now, calendar: calendar),
            let end = CalcDateTime.day(parts[1], now: now, calendar: calendar) else { return nil }
        let negative = end < start
        let components = calendar.dateComponents([.year, .month], from: negative ? end : start, to: negative ? start : end)
        guard let years = components.year, let months = components.month else { return nil }
        let text = "\(negative ? "-" : "")\(years) yr \(months) mo"
        return CalcResult(expression: raw, sourceBadge: parts[0], targetBadge: parts[1], payload: .value(display: text, copyText: text))
    }
}
