import Foundation
import Testing
@testable import MacManagerCore

@Test func calculatorNaturalDatePeriodsAndFacts() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
    calendar.locale = Locale(identifier: "en_GB")
    calendar.firstWeekday = 2
    calendar.minimumDaysInFirstWeek = 4
    let now = try #require(calendar.date(from: DateComponents(year: 2024, month: 12, day: 30, hour: 12)))
    func answer(_ query: String) -> CalcResult? { CalcEngine.evaluate(query, now: now, calendar: calendar) }
    #expect(answer("in 3 days") != nil)
    #expect(answer("next week") != nil)
    #expect(answer("last month") != nil)
    #expect(answer("end of month") != nil)
    #expect(answer("start of next week") != nil)
    #expect(answer("week number")?.payload == .number(1))
    #expect(answer("day of year")?.payload == .number(365))
    #expect(answer("age 2000-12-31")?.payload == .number(23, suffix: " years"))
    #expect(answer("age 31 december") == nil)
    #expect(answer("days between 2024-02-28 and 2024-03-01")?.payload == .number(2, suffix: " days"))
    #expect(answer("workdays between 2024-03-01 and 2024-03-04")?.payload == .number(1, suffix: " workday"))
    #expect(answer("days from 2024-12-31 to 2025-01-02")?.payload == .number(2, suffix: " days"))
    #expect(answer("2024-12-31 to 2025-01-02")?.payload == .number(2, suffix: " days"))
    #expect(answer("workdays between 2024-03-04 and 2024-03-01")?.payload == .number(-1, suffix: " workday"))
    #expect(answer("days until 29.10") != nil)
    #expect(answer("christmas + 2 days") != nil)
    #expect(answer("days until christmas")?.payload == .number(360, suffix: " days"))
    #expect(answer("the 29th of october") != nil)
    for query in ["week", "christmas", "calendar", "age", "age 2100-01-01", "start of", "days between today and", "1/2 to 3/4"] {
        #expect(answer(query) == nil, "Query: \(query)")
    }
    let jan = try #require(calendar.date(from: DateComponents(year: 2021, month: 1, day: 1)))
    #expect(CalcEngine.evaluate("week number", now: jan, calendar: calendar)?.payload == .number(53))
    calendar.firstWeekday = 1
    calendar.minimumDaysInFirstWeek = 1
    #expect(CalcEngine.evaluate("week number", now: jan, calendar: calendar)?.payload == .number(1))
    let context = LocalCalculator.Context(language: "pl", now: now, locale: Locale(identifier: "pl_PL"), calendar: calendar)
    #expect(LocalCalculator.result("days until 29.10", context: context) != nil)
    #expect(LocalCalculator.result("1,5+2", context: context)?.action == .copy("3.5"))
    #expect(LocalCalculator.result("days between 2024-02-28 and 2024-03-01", context: context)?.action == .copy("2 dni"))
}

@Test func calculatorDatedZonesAndDST() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
    calendar.locale = Locale(identifier: "en_GB@hours=h23")
    let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 1, day: 1, hour: 12)))
    func answer(_ query: String) -> CalcResult? { CalcTimeZone.evaluate(query, now: now, calendar: calendar) }
    let summer = try #require(answer("2026-07-01 at 12pm et in utc"))
    if case .value(let text, _) = summer.payload { #expect(text.contains("16:00")) } else { Issue.record("Expected value") }
    #expect(answer("2026-03-08 at 2:30am et in utc") == nil)
    let fold = try #require(answer("2026-11-01 at 1:30am et in utc"))
    if case .value(let text, _) = fold.payload { #expect(text.contains("05:30")) } else { Issue.record("Expected value") }
    #expect(answer("2026-03-07 11pm-2:30am et in utc") == nil)
    #expect(answer("2026-03-08 11pm-2:30am et in utc") != nil)
    #expect(answer("9am-5pm et in cet") != nil)
    #expect(answer("12pm utc+05:30 in utc") != nil)
    #expect(answer("12pm utc+15:00 in utc") == nil)
    #expect(answer("1pm et in london, tokyo, sydney") != nil)
    #expect(answer("1pm et in london, tokyo") != nil)
    #expect(answer("1pm et in london, tokyo, nonsense") == nil)
    #expect(answer("1pm et in london, tokyo,") == nil)
    #expect(answer("1pm et in london, tokyo, sydney, paris, berlin, rome, oslo") == nil)
    let cross = try #require(answer("2026-12-31 at 11pm et in tokyo"))
    if case .value(_, let copy) = cross.payload { #expect(copy.contains("2027")) } else { Issue.record("Expected value") }
    let late = try #require(calendar.date(from: DateComponents(year: 2026, month: 1, day: 1, hour: 1)))
    let sourceDay = try #require(CalcTimeZone.evaluate("today at 12pm et in utc", now: late, calendar: calendar))
    #expect(sourceDay.expression.contains("2025"))
    var twelveHour = calendar
    twelveHour.locale = Locale(identifier: "en_US@hours=h12")
    let twelve = try #require(CalcTimeZone.evaluate("2026-07-01 at 12pm et in utc", now: now, calendar: twelveHour))
    if case .value(let text, _) = twelve.payload { #expect(text.localizedCaseInsensitiveContains("pm")) } else { Issue.record("Expected value") }
    var polish = calendar
    polish.locale = Locale(identifier: "pl_PL@hours=h23")
    let localized = try #require(CalcTimeZone.evaluate("2026-07-01 at 12pm et in utc", now: now, calendar: polish))
    if case .value(let text, _) = localized.payload { #expect(text.contains(" o ")) } else { Issue.record("Expected value") }
}

@Test func calculatorPolishDayCountsUseTheRightForm() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    calendar.locale = Locale(identifier: "pl_PL")
    let now = try #require(calendar.date(from: DateComponents(year: 2024, month: 3, day: 4)))
    for (query, count, suffix) in [
        ("days between 2024-03-04 and 2024-03-05", 1.0, " dzień"),
        ("days between 2024-03-05 and 2024-03-04", -1, " dzień"),
        ("days between 2024-03-04 and 2024-03-06", 2, " dni"),
        ("workdays between 2024-03-04 and 2024-03-05", 1, " dzień roboczy"),
        ("workdays between 2024-03-04 and 2024-03-07", 3, " dni robocze"),
        ("workdays between 2024-03-04 and 2024-03-11", 5, " dni roboczych"),
        ("workdays between 2024-03-04 and 2024-03-20", 12, " dni roboczych"),
        ("workdays between 2024-03-04 and 2024-04-03", 22, " dni robocze"),
        ("workdays between 2024-03-04 and 2024-03-04", 0, " dni roboczych")
    ] {
        #expect(CalcEngine.evaluate(query, now: now, calendar: calendar)?.payload == .number(count, suffix: suffix),
                "Query: \(query)")
    }
}

@Test func calculatorBoundaryArithmeticAndZoneSpellings() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    calendar.locale = Locale(identifier: "en_GB")
    let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 7, day: 10, hour: 9)))
    func answer(_ query: String) -> CalcResult.Payload? {
        CalcEngine.evaluate(query, now: now, calendar: calendar)?.payload
    }
    let expected = try #require(answer("2026-07-31 + 2 days"))
    #expect(answer("end of month + 2 days") == expected)
    #expect(answer("end  of month  + 2 days") == expected)
    #expect(answer("start of next month + 1 day") == expected)
    #expect(answer("end of month") != nil)
    #expect(answer("end of story + 2 days") == nil)
    func zone(_ query: String) -> CalcResult.Payload? {
        CalcTimeZone.evaluate(query, now: now, calendar: calendar)?.payload
    }
    let range = try #require(zone("9am-5pm et in utc"))
    #expect(zone("9am\u{2013}5pm et in utc") == range)
    let dated = try #require(zone("tomorrow at 1pm et in utc"))
    #expect(zone("tomorrow at 1 pm et in utc") == dated)
}
