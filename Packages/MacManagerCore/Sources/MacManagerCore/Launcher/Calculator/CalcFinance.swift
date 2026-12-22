// Adapted from Tinycast CalcFinance.swift at 6bf543fc6e2d7b4ef00726fcc4c492e471d116e6.
// Copyright (C) 2026 Abue Ammar. AGPL-3.0-or-later; used under AGPL-3.0.
import Foundation

enum CalcFinance {
    static func evaluate(_ tokens: [CalcToken], query: String, rates: CurrencyRates?) -> CalcResult? {
        if tokens.starts(with: [.ident("return"), .ident("of")]),
            let separator = tokens.firstIndex(of: .ident("to")), separator > 2 {
            let start = Array(tokens[2..<separator]), end = Array(tokens[(separator + 1)...])
            let ratio = [.op(.open)] + end + [.op(.close), .op(.divide), .op(.open)] + start + [.op(.close)]
            var parser = CalcExpressionParser(tokens: ratio, rates: rates)
            guard let value = parser.parse(), case .scalar = value.kind else { return nil }
            let percent = (value.amount - 1) * 100
            guard percent.isFinite else { return nil }
            return CalcResult(expression: query, sourceBadge: "Expression", targetBadge: "Return", payload: .number(percent, suffix: "%"))
        }
        let forms: [([CalcToken], Int)] = [
            ([.ident("compound")], 0), ([.ident("future"), .ident("value"), .ident("of")], 0),
            ([.ident("present"), .ident("value"), .ident("of")], 1),
            ([.ident("monthly"), .ident("loan"), .ident("payment")], 2),
            ([.ident("loan"), .ident("interest")], 3)
        ]
        guard let (head, mode) = forms.first(where: { tokens.starts(with: $0.0) }) else { return nil }
        var rest = Array(tokens.dropFirst(head.count))
        guard let at = rest.firstIndex(of: .ident("at")), at > 0,
            let percent = rest.firstIndex(of: .op(.percent)), percent > at + 1,
            let termAt = rest.firstIndex(of: .ident("for")), termAt > percent else { return nil }
        var principalParser = CalcExpressionParser(tokens: Array(rest[..<at]), rates: rates)
        guard let principal = principalParser.parse(), !principal.isBoolean, !principal.isPercent,
            principal.amount >= 0, let rate = CalcExpressionParser.scalar(Array(rest[(at + 1)..<percent])),
            rate >= 0, rate.isFinite else { return nil }
        if case .unit = principal.kind { return nil }
        let ratePeriod = Array(rest[(percent + 1)..<termAt])
        let annualRate: Double
        switch ratePeriod {
        case [], [.ident("per"), .ident("year")], [.ident("annually")]: annualRate = rate / 100
        case [.ident("per"), .ident("month")]: annualRate = rate * 12 / 100
        default: return nil
        }
        rest = Array(rest[(termAt + 1)...])
        var frequency = 1.0
        if rest.count >= 2, case .ident(let name) = rest.last,
            rest[rest.count - 2] == .ident("compounded") {
            guard let count = ["annually": 1.0, "yearly": 1, "monthly": 12, "quarterly": 4][name] else { return nil }
            // Loan expressions use monthly payment/interest periods. Do not silently
            // discard an explicitly contradictory compounding instruction.
            guard mode <= 1 || count == 12 else { return nil }
            frequency = count
            rest.removeLast(2)
        }
        guard rest.count == 2, case .ident(let unit) = rest[1],
            let length = CalcQuantity.numberValue(rest[0]), length > 0, length.isFinite,
            ["year", "years", "month", "months"].contains(unit) else { return nil }
        let years = unit.hasPrefix("month") ? length / 12 : length
        guard years > 0, years <= 1000, annualRate.isFinite else { return nil }
        let output: Double
        if mode <= 1 {
            let growth = pow(1 + annualRate / frequency, frequency * years)
            guard growth.isFinite, growth > 0 else { return nil }
            output = mode == 0 ? principal.amount * growth : principal.amount / growth
        } else {
            let periods = years * 12
            guard periods.rounded() == periods, periods >= 1 else { return nil }
            let monthlyRate = annualRate / 12
            let factor = monthlyRate == 0 ? 1 / periods : monthlyRate / (-expm1(-periods * log1p(monthlyRate)))
            let payment = principal.amount * factor
            // Without a rate there is no interest; the subtraction would leave a rounding residue.
            output = mode == 2 ? payment : monthlyRate == 0 ? 0 : payment * periods - principal.amount
        }
        guard output.isFinite else { return nil }
        let badge = ["Future Value", "Present Value", "Monthly Payment", "Loan Interest"][mode]
        let payload: CalcResult.Payload
        switch principal.kind {
        case .currency(let currency):
            let text = CalcFormatter.currency(output) + " " + currency.code
            payload = .value(display: text, copyText: text)
        case .scalar: payload = .number(output)
        case .unit: return nil
        }
        return CalcResult(expression: query, sourceBadge: "Expression", targetBadge: badge, payload: payload)
    }
}
