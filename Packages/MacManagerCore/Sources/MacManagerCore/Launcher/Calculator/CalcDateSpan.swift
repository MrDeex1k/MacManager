// Adapted from Tinycast CalcDateTime.swift at 6bf543fc6e2d7b4ef00726fcc4c492e471d116e6.
// Copyright (C) 2026 Abue Ammar. AGPL-3.0-or-later; used under AGPL-3.0.
import Foundation

enum CalcDateSpan {
    static func evaluate(_ raw: String, now: Date, calendar: Calendar) -> CalcResult? {
        let query = raw.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let prefixes: [(String, Bool, String)] = [
            ("workdays between ", true, " and "), ("business days between ", true, " and "),
            ("days between ", false, " and "), ("workdays from ", true, " to "),
            ("business days from ", true, " to "), ("days from ", false, " to ")
        ]
        let selected = prefixes.first(where: { query.hasPrefix($0.0) })
        guard selected != nil || (query.contains(" to ") && query.contains("-")) else { return nil }
        let (prefix, isWork, connector) = selected ?? ("", false, " to ")
        let remainder = String(query.dropFirst(prefix.count))
        let parts = remainder.components(separatedBy: connector)
        guard parts.count == 2, let start = CalcDateTime.day(parts[0], now: now, calendar: calendar),
            let end = CalcDateTime.day(parts[1], now: now, calendar: calendar) else { return nil }
        let first = calendar.startOfDay(for: start), last = calendar.startOfDay(for: end)
        guard let days = calendar.dateComponents([.day], from: first, to: last).day, abs(days) <= 100_000 else { return nil }
        var count = days
        if isWork {
            let direction = days < 0 ? -1 : 1
            let lower = days < 0 ? last : first
            var perWeek = 0
            var remainderCount = 0
            for offset in 0..<7 {
                guard let date = calendar.date(byAdding: .day, value: offset, to: lower) else { return nil }
                if !calendar.isDateInWeekend(date) {
                    perWeek += 1
                    if offset < abs(days) % 7 { remainderCount += 1 }
                }
            }
            count = direction * (abs(days) / 7 * perWeek + remainderCount)
        }
        let polish = calendar.locale?.language.languageCode?.identifier == "pl"
        let suffix = polish ? polishSuffix(abs(count), isWork: isWork)
            : (isWork ? (abs(count) == 1 ? " workday" : " workdays") : (abs(count) == 1 ? " day" : " days"))
        return CalcResult(expression: raw, sourceBadge: parts[0], targetBadge: parts[1],
                          payload: .number(Double(count), suffix: suffix))
    }

    private static func polishSuffix(_ count: Int, isWork: Bool) -> String {
        if count == 1 { return isWork ? " dzień roboczy" : " dzień" }
        guard isWork else { return " dni" }
        let isFew = (2...4).contains(count % 10) && !(12...14).contains(count % 100)
        return isFew ? " dni robocze" : " dni roboczych"
    }
}
