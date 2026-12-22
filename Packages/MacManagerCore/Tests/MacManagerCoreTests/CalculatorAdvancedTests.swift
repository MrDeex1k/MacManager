import Foundation
import Testing
@testable import MacManagerCore

@Test func calculatorAdvancedStatisticsAndLanguage() {
    for (query, expected) in [
        ("median(1,3,2)", "2"), ("count(1,3,2)", "3"),
        ("stddev(2,4,4,4,5,5,7,9)", "2"), ("stddev(3)", "0"),
        ("median(1 m,300 cm,2 m)", "2 m"), ("count(1 m,2 m)", "2"),
        ("median of 1, 3 and 2", "2"), ("median of 1, 3, 2", "2"), ("median of 1,3,2", "2"),
        ("count of 1,3,2", "3"), ("standard deviation of 2,4,4,4,5,5,7,9", "2"),
        ("sample standard deviation of 1,3", "1.414213562"), ("what is median of 1,3,2", "2"), ("1,000 + 2", "1002"), ("stddev(1000000000000,1000000000002)", "1"),
        ("stddev(-2,-2,-2)", "0"), ("samplestddev(1,3)", "1.414213562"),
        ("what is 2 plus 3 times 4", "14"), ("calculate 8 divided by 2", "4"),
        ("2 multiplied by 3 plus 1", "7"), ("10 km per hour to m/s", "2.777777778 m/s"),
        ("convert 2 m into cm", "200 cm")
    ] {
        #expect(LocalCalculator.result(query, language: "en")?.action == .copy(expected), "Query: \(query)")
    }
    #expect(LocalCalculator.result("median(1;3;2)", language: "pl")?.action == .copy("2"))
    #expect(LocalCalculator.result("stddev(1,5;2,5)", language: "pl")?.action == .copy("0.5"))
    #expect(LocalCalculator.result("median(1;3;2)", language: "pl")?.subtitle == "Mediana")
    for query in ["stddev()", "samplestddev(1)", "median(1 m,2 s)", "median($1,2 eur)", "calculate safari"] {
        #expect(LocalCalculator.result(query, language: "en") == nil, "Query: \(query)")
    }
}

@Test func calculatorAdvancedFinanceAndMixedUnits() {
    for (query, expected) in [
        ("compound 1000 at 5% for 2 years", "1102.5"),
        ("present value of 1102.5 at 5% for 2 years", "1000"),
        ("monthly loan payment 1200 at 0% for 1 year", "100"),
        ("monthly loan payment 1200 at 1% per month for 1 year", "106.6185464"),
        ("loan interest 1200 at 0% for 1 year", "0"), ("loan interest 100 at 0% for 1 year", "0"),
        ("return of 100 to 125", "25%"),
        ("compound $1000 at 5% for 2 years", "1102.50 USD"),
        ("1.5 ft to feet and inches", "1 ft 6 in"),
        ("11.99999999999 in to feet+inches", "1 ft"),
        ("0 lb to pounds+ounces", "0 oz"),
        ("-1.5 lb to pounds and ounces", "-1 lb 8 oz"),
        ("between 2020-01-01 and 2022-04-01 to years and months", "2 yr 3 mo"),
        ("between 2022-04-01 and 2020-01-01 to years and months", "-2 yr 3 mo")
    ] {
        #expect(LocalCalculator.result(query, language: "en")?.action == .copy(expected), "Query: \(query)")
    }
    #expect(LocalCalculator.result("compound 1000 at 5% for 2 years", language: "pl")?.subtitle == "Wartość przyszła")
    #expect(LocalCalculator.result("compound 1000 at 12% for 1 year compounded monthly", language: "en")?.action
            == .copy("1126.82503"))
    #expect(LocalCalculator.result("compound 1000 at 1% per month for 1 year compounded monthly", language: "en")?.action
            == .copy("1126.82503"))
    for query in ["compound 1000 at 5% for 0 years", "compound 1000 at 1e308% for 1000 years", "monthly loan payment 100 at 5% for -1 year", "return of 0 to 100", "return of $100 to 200 eur", "1 year to years and months"] {
        #expect(LocalCalculator.result(query, language: "en") == nil, "Query: \(query)")
    }
}

@Test func calculatorRejectsContradictoryLoanPeriodsAndAffineDeviationUnits() {
    for query in [
        "monthly loan payment 1200 at 5% for 1 year compounded annually",
        "loan interest 1200 at 5% for 1 year compounded quarterly",
        "stddev(0 celsius,100 celsius) to fahrenheit",
        "samplestddev(32 fahrenheit,212 fahrenheit)"
    ] {
        #expect(LocalCalculator.result(query, language: "en") == nil, "Query: \(query)")
    }
    #expect(LocalCalculator.result("monthly loan payment 1200 at 0% for 1 year compounded monthly", language: "en")?.action == .copy("100"))
    #expect(LocalCalculator.result("stddev(1 m,300 cm)", language: "en")?.action == .copy("1 m"))
    #expect(LocalCalculator.result("median(0 celsius,100 celsius) to fahrenheit", language: "en")?.action == .copy("122 °F"))
}

@Test func calculatorFractionDisplayAndSuperscriptUnits() {
    #expect(CalcEngine.evaluate("500.5 as fraction", now: .now, calendar: .current)?.payload == .value(display: "1001/2", copyText: "1001/2"))
    #expect(LocalCalculator.result("1/2 m² to cm²", language: "en")?.action == .copy("5000 cm²"))
    #expect(LocalCalculator.result("1/2 m³ to l", language: "en")?.action == .copy("500 L"))
}
