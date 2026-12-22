import Foundation
import Testing
@testable import MacManagerCore

@Test func calculatorStageSixExamples() {
    for (query, expected) in [
        ("5/16 inch in mm", "7.9375 mm"), ("1 1/2 cups to ml", "354.8823548 mL"),
        ("-1 1/2 cups to ml", "-354.8823548 mL"), ("5\" to mm", "127 mm"),
        ("1/3 to 2 dp", "0.33"), ("1.26 rounded down to 1 dp", "1.2"),
        ("12 to nearest 5", "10"), ("0.75 as fraction", "3/4"),
        ("30 mpg to l/100km", "7.840486111 L/100km"), ("10 km/h to min/km", "6 min/km"),
        ("split 120 between 4", "30"), ("120 split 4 ways", "30"),
        ("$1 + $2", "3.00 USD"), ("6.5 l/100km to mpg", "36.18685897 mpg"),
        ("100 mi / 4 gal to l/100km", "9.408583333 L/100km"),
        ("24.5 l / 350 km to mpg", "33.60208333 mpg"),
        ("5' to inches", "60 in"), ("-1.21 rounded up to 1 dp", "-1.2"),
        ("2 kg rounded down", "2 kg"), ("1.5 kg as fraction", "3/2 kg"),
        ("1/3 to 2 decimal places", "0.33"), ("1 m to cm to 2 dp", "100 cm"),
        ("1 / 3 split 2 to 2 dp", "0.17"), ("10 m split 2 to cm", "500 cm"),
        ("1 / 2 inch", "0.5 in^-1"), ("5 / 2", "2.5"),
        ("6 min/km to km/h", "10 km/h")
    ] {
        #expect(LocalCalculator.result(query, language: "en")?.action == .copy(expected), "Query: \(query)")
    }
    for query in ["0 mpg to l/100km", "1 m2 to mpg", "5 m * 4 m to mpg", "1 hz to s", "$1 to eur", "$1 + 2 eur", "1/0 inch to mm", "120 split 1.2 ways", "split 120 between 0", "1 to nearest 0", "1e400 split 2"] {
        #expect(LocalCalculator.result(query, language: "en") == nil, "Query: \(query)")
    }
    #expect(LocalCalculator.result("120 split 4", language: "pl")?.subtitle == "Na osobę")
    #expect(LocalCalculator.result("120 split 4", language: "en")?.subtitle == "Per person")
    #expect(LocalCalculator.result("1,25 to 1 dp", language: "pl")?.action == .copy("1.3"))
    #expect(LocalCalculator.result("max(1;2)", language: "pl")?.action == .copy("2"))
    let split = CalcEngine.evaluate("120 split 4", now: .now, calendar: .current)
    #expect(split?.sourceBadge == "Expression")
    #expect(split?.targetBadge == "Per Person")
}

@Test func calculatorSplitsBeforeFormatting() {
    for (query, expected) in [
        ("120 split 4", "30"), ("85 + 20% split 3", "34"),
        ("$1 / 6 split 2", "0.08 USD"), ("150 min to timespan split 2", "1 hr 15 min")
    ] {
        #expect(LocalCalculator.result(query, language: "en")?.action == .copy(expected), "Query: \(query)")
    }
    for query in ["120 split 0", "120 split 1.5", "120 split 10001", "120 split -2"] {
        #expect(LocalCalculator.result(query, language: "en") == nil, "Query: \(query)")
    }
}

/// Exercises both seasons to distinguish Nashville's changing UTC offset from Bali's fixed offset.
@Test func calculatorCityAliasesUseLocalZoneInWinterAndSummer() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.locale = Locale(identifier: "en_GB")
    calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
    for month in [1, 7] {
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: month, day: 15)))
        for (city, zone, expected) in [
            ("nashville", "Chicago", month == 1 ? "18:00" : "17:00"),
            ("bali", "Makassar", "04:00"), ("denpasar", "Makassar", "04:00")
        ] {
            let result = try #require(CalcTimeZone.evaluate("12:00 \(city) to utc", now: now, calendar: calendar))
            #expect(result.sourceBadge == zone)
            #expect(result.payload == .value(display: expected, copyText: expected))
        }
    }
}

/// Checks that unary signs preserve relative percentages without changing multiplication or exponent precedence.
@Test func calculatorPreservesSignedRelativePercentages() {
    for (query, expected) in [
        ("200 + -10%", "180"), ("200 - -10%", "220"),
        ("200 + (-10%)", "180"), ("200 + --10%", "220"),
        ("200 + +10%", "220"), ("-10%", "-0.1"),
        ("200 * -10%", "-20"), ("-2^2", "-4")
    ] {
        #expect(LocalCalculator.result(query, language: "en")?.action == .copy(expected), "Query: \(query)")
    }
}

/// Checks Polish function arguments with and without fractions alongside English comma-separated arguments.
@Test func calculatorAcceptsPolishArgumentSeparatorsWithoutDecimalFractions() {
    for (query, expected) in [
        ("max(1;2)", "2"), ("pow(2;3)", "8"),
        ("round(1,25;1)", "1.3"), ("max(1.5;2)", "2"),
        ("1.5+2", "3.5"), ("1,5+2", "3.5")
    ] {
        #expect(LocalCalculator.result(query, language: "pl")?.action == .copy(expected), "Query: \(query)")
    }
    #expect(LocalCalculator.result("max(1,2)", language: "en")?.action == .copy("2"))
}

/// Covers direct date parsing and date arithmetic at the supported calendar boundaries.
@Test func calculatorRejectsDatesOutsideSupportedYears() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let context = LocalCalculator.Context(language: "en", now: Date(timeIntervalSince1970: 0), calendar: calendar)
    for query in ["january 1 10000 at 12:00", "january 1 999999 at 12:00", "february 30 2026 at 12:00",
                  "january 1 -1 at 12:00", "today - 2000 years", "monday in 10000 years"] {
        #expect(LocalCalculator.result(query, context: context) == nil, "Query: \(query)")
    }
    #expect(LocalCalculator.result("january 1 9999 at 12:00", context: context) != nil)
    #expect(LocalCalculator.result("february 29 2024 at 12:00", context: context) != nil)
}

@Test func calculatorAcceptsBareDenominatorsWithoutChangingUnitJuxtaposition() {
    let cases = [
        ("100 / s", "100 Hz"), ("100 / (s)", "100 Hz"),
        ("1000 / (3/s)", "333.3333333 s"),
        ("65535 / (100/s) to minutes", "10.9225 min"),
        ("1000 / 3 / s", "333.3333333 Hz"), ("10 km / h", "10 km/hr"),
        ("day s", "86,400 s")
    ]
    for (query, expected) in cases {
        #expect(LocalCalculator.result(query, language: "en")?.title == expected, "Query: \(query)")
    }
    for query in ["100 / sec", "m s", "100 / s / 0"] {
        #expect(LocalCalculator.result(query, language: "en") == nil, "Query: \(query)")
    }
}

@Test func calculatorConversionBindsWholeTermsAndFunctionArguments() {
    let cases = [
        ("10 m in cm / 2", "500 cm"), ("2 * 5 m in cm / 2", "500 cm"),
        ("5 ft 3 in in cm / 2", "80.01 cm"),
        ("10 kg + 500 g to g", "10,500 g"),
        ("100km/h in m/s / 2", "13.88888889 m/s"),
        ("2m * 3m to cm2 + 1 cm2", "60,001 cm²"),
        ("round(10 m in cm)", "1,000 cm"),
        ("max(10 m in cm, 900 cm)", "1,000 cm"),
        ("min(round(10 m in cm), 900 cm)", "900 cm"),
        ("10 kg to g == 10000 g", "true")
    ]
    for (query, expected) in cases {
        #expect(LocalCalculator.result(query, language: "en")?.title == expected, "Query: \(query)")
    }
    #expect(LocalCalculator.result("10,5 m in cm / 2", language: "pl")?.title == "525 cm")
    for query in ["10 m in cm / 0", "10 m in cm / (2 - 2)", "10 m in cm nonsense / 2",
                  "10 m in cm / nonsense", "10 m in cm / (2 +)", "10 m in cm)",
                  "10 kg to lb to oz", "max(10 m in cm,)"] {
        #expect(LocalCalculator.result(query, language: "en") == nil, "Query: \(query)")
    }
}

@Test func calculatorFuelRatiosRemainConvertibleAfterScalarArithmeticAndSplit() {
    for (query, expected) in [
        ("(100 mi / 4 gal) * 2 to mpg", "50 mpg"),
        ("2 * (100 mi / 4 gal) to mpg", "50 mpg"),
        ("(100 mi / 4 gal) / 2 to mpg", "12.5 mpg"),
        ("100 mi / 4 gal split 2 to mpg", "12.5 mpg"),
        ("1 / (100 mi / 4 gal) to l/100km", "9.408583333 L/100km"),
        ("sum(100 mi / 4 gal, 100 mi / 4 gal) to mpg", "50 mpg"),
        ("average(100 mi / 4 gal, 200 mi / 4 gal) to mpg", "37.5 mpg"),
        ("100 mi / 4 gal + 100 mi / 4 gal to mpg", "50 mpg"),
        ("100 mi / 4 gal + 10% to mpg", "27.5 mpg"),
        ("-(100 mi / 4 gal) to mpg", "-25 mpg"),
        ("abs(100 mi / 4 gal) to mpg", "25 mpg"),
        ("round((100 mi / 4 gal), 2) to km / l", "10.62859269 km/L"),
        ("(100 mi / 4 gal) ^ 1 to mpg", "25 mpg"),
        ("(1 / (25 mpg)) to mpg", "25 mpg"),
        ("25 mpg to km/l", "10.62859269 km/L"),
        ("25 mpg to km / l", "10.62859269 km/L"),
        ("25 mpg to l / km", "0.09408583333 L/km"),
        ("100 mi / 4 gal to km / l", "10.62859269 km/L"),
        ("100 mi / gal to mpg", "100 mpg")
    ] {
        #expect(LocalCalculator.result(query, language: "en")?.action == .copy(expected), "Query: \(query)")
    }
    for query in ["(5 m * 4 m) / 2 to mpg", "2 * (5 m * 4 m) to l/100km", "1 / (5 m2) to mpg",
                  "sum(5 m2, 100 mi / 4 gal) to mpg", "count(100 mi / 4 gal) to mpg", "25 mpg to m2"] {
        #expect(LocalCalculator.result(query, language: "en") == nil)
    }
}

@Test func recurringCalculatorLeapDayUsesTheRequestedDirection() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    let now = try #require(calendar.date(from: DateComponents(year: 2100, month: 11, day: 24)))
    for (query, explicit) in [
        ("days until February 29", "days until 2104-02-29"),
        ("days since February 29", "days since 2096-02-29")
    ] {
        let expected = try #require(CalcEngine.evaluate(explicit, now: now, calendar: calendar))
        #expect(CalcEngine.evaluate(query, now: now, calendar: calendar)?.payload == expected.payload)
    }
    #expect(CalcEngine.evaluate("days until April 31", now: now, calendar: calendar) == nil)
    let nearPrevious = try #require(calendar.date(from: DateComponents(year: 2025, month: 3, day: 1)))
    let previous = try #require(CalcEngine.evaluate("February 29 2024", now: nearPrevious, calendar: calendar))
    #expect(CalcEngine.evaluate("February 29", now: nearPrevious, calendar: calendar)?.payload == previous.payload)
}

@Test func calculatorConvertsBareCelsiusFahrenheitAndOrdinalDegreeSign() {
    for (query, expected) in [
        ("20c", "68 °F"),
        ("20 c", "68 °F"),
        ("20ºc", "68 °F"),
        ("20°c", "68 °F"),
        ("72f", "22.22222222 °C"),
        ("72 f", "22.22222222 °C"),
        ("72ºf", "22.22222222 °C"),
        ("72°f", "22.22222222 °C"),
        ("100 c to f", "212 °F"),
        ("32ºf to ºc", "0 °C")
    ] {
        #expect(LocalCalculator.result(query, language: "en")?.action == .copy(expected), "Query: \(query)")
    }
    // `5 k` (with space) is excluded from bare Kelvin conversion so it stays an app search;
    // `5k` (attached) is parsed as the numeric suffix 5,000 by the tokenizer.
    #expect(LocalCalculator.result("5 k", language: "en") == nil)
    #expect(LocalCalculator.result("5k", language: "en")?.action == .copy("5000"))
}
