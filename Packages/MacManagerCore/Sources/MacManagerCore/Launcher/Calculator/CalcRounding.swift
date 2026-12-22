// Adapted from Tinycast CalcRounding.swift at 6bf543fc6e2d7b4ef00726fcc4c492e471d116e6.
// Copyright (C) 2026 Abue Ammar. AGPL-3.0-or-later; used under AGPL-3.0.
import Foundation

enum CalcRounding {
    static func evaluate(_ tokens: [CalcToken], query: String, rates: CurrencyRates?) -> CalcResult? {
        guard tokens.contains(where: { [.ident("rounded"), .ident("dp"), .ident("decimal"), .ident("nearest"), .ident("fraction")].contains($0) }) else { return nil }
        guard let marker = tokens.lastIndex(of: .ident("rounded"))
            ?? tokens.lastIndex(where: { $0 == .ident("to") || $0 == .ident("as") }), marker > 0 else { return nil }
        let source = Array(tokens[..<marker])
        let conversion = CalcQuantity.conversionTarget(source, from: 0, to: source.count)
        let end = conversion?.start ?? source.count
        var parser = CalcExpressionParser(tokens: Array(source[..<end]), rates: rates)
        guard var value = parser.parse(), !value.isBoolean else { return nil }
        if let conversion {
            guard let converted = parser.converted(value, to: conversion.name) else { return nil }
            value = converted
        }
        var target = Array(tokens[marker...])
        var rule: FloatingPointRoundingRule = .toNearestOrAwayFromZero
        if target.first == .ident("rounded") {
            target.removeFirst()
            if target.first == .ident("up") { rule = .up; target.removeFirst() }
            else if target.first == .ident("down") { rule = .down; target.removeFirst() }
        }
        var fraction = false
        if target == [.ident("as"), .ident("fraction")] || target == [.ident("as"), .ident("a"), .ident("fraction")] {
            fraction = true
        } else {
            if target.first == .ident("to") { target.removeFirst() }
            if target.first == .ident("the") { target.removeFirst() }
            if target.first == .ident("nearest") {
                target.removeFirst()
                guard let step = CalcExpressionParser.scalar(target), step > 0, step.isFinite else { return nil }
                value.amount = (value.effective / step).rounded(rule) * step
            } else if let first = target.first, case .number(let places) = first,
                (Array(target.dropFirst()) == [.ident("dp")]
                    || Array(target.dropFirst()) == [.ident("decimal"), .ident("places")]
                    || Array(target.dropFirst()) == [.ident("decimal"), .ident("place")]),
                places.rounded() == places, (0...15).contains(places) {
                let scale = pow(10, places)
                value.amount = (value.effective * scale).rounded(rule) / scale
            } else if target.isEmpty {
                value.amount = value.effective.rounded(rule)
            } else { return nil }
        }
        guard value.amount.isFinite else { return nil }
        let text: String
        if fraction {
            guard let pair = simplestFraction(value.effective) else { return nil }
            text = pair.1 == 1 ? "\(pair.0)" : "\(pair.0)/\(pair.1)"
        } else { text = CalcFormatter.copyText(value.amount) }
        let suffix: String
        switch value.kind {
        case .scalar: suffix = ""
        case .unit(let unit): suffix = " " + unit.symbol
        case .currency(let currency): suffix = " " + currency.code
        }
        let output = text + suffix
        return CalcResult(expression: query, sourceBadge: "Expression", targetBadge: fraction ? "Fraction" : "Rounded",
                          payload: .value(display: fraction ? output : CalcFormatter.grouped(text) + suffix, copyText: output))
    }

    private static func simplestFraction(_ value: Double) -> (Int, Int)? {
        guard value.isFinite, abs(value) < 1e9 else { return nil }
        let target = abs(value)
        var (pn, n, pd, d) = (0.0, 1.0, 1.0, 0.0)
        var remainder = target
        for _ in 0..<32 {
            let whole = remainder.rounded(.down)
            (pn, n) = (n, whole * n + pn)
            (pd, d) = (d, whole * d + pd)
            guard d <= 10_000, n <= Double(Int.max) else { return nil }
            if abs(n / d - target) <= 1e-9 * max(1, target) { return (value < 0 ? -Int(n) : Int(n), Int(d)) }
            remainder = 1 / (remainder - whole)
            guard remainder.isFinite else { return nil }
        }
        return nil
    }
}
