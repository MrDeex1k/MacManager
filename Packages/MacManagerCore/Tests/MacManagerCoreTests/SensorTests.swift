import Foundation
import Testing
import MMHardware
@testable import MacManagerCore

@Test func sensorValidationDistinguishesStoppedFansAndUnavailableTemperatures() {
    let fan = HardwareSensorDescriptor(key: "F0Ac", kind: .fan)
    let temperature = HardwareSensorDescriptor(key: "Te05", kind: .temperature)
    #expect(HardwareSensorReading(sensor: fan, rawValue: 0).value == 0)
    #expect(HardwareSensorReading(sensor: fan, rawValue: -1).value == nil)
    #expect(HardwareSensorReading(sensor: temperature, rawValue: 0).value == nil)
    #expect(HardwareSensorReading(sensor: temperature, rawValue: -4).value == nil)
    #expect(HardwareSensorReading(sensor: temperature, rawValue: .infinity).value == nil)
    #expect(HardwareSensorReading(sensor: temperature, rawValue: 151).value == nil)
    #expect(HardwareSensorReading(sensor: temperature, rawValue: 120).value == 120)
    #expect(HardwareSensorReading(sensor: temperature, rawValue: 120.nextUp).value == nil)
    #expect(HardwareSensorReading(sensor: temperature, rawValue: 0.1).value == 0.1)
    #expect(HardwareSensorReading(sensor: temperature, rawValue: .nan).value == nil)
    #expect(HardwareSensorReading(sensor: temperature, rawValue: 54.5).value == 54.5)
}

@Test func temperatureAveragesExcludeReadingsAbove120() {
    let catalog = SensorCatalog(processor: "Apple M4 Pro")
    let snapshot = HardwareSensorSnapshot(uptime: 1, fans: .passive, readings: [
        .init(sensor: .init(key: "Tg1U", kind: .temperature), rawValue: 60),
        .init(sensor: .init(key: "Tg1k", kind: .temperature), rawValue: 121),
        .init(sensor: .init(key: "TCMb", kind: .temperature), rawValue: 121)
    ], catalog: catalog)
    #expect(snapshot.gpuTemperature == 60)
    #expect(snapshot.cpuTemperature == nil)
}

@Test func fanInventoryDoesNotTreatFailureAsPassiveCooling() {
    #expect(FanInventory(rawCount: nil) == .unavailable)
    #expect(FanInventory(rawCount: .nan) == .unavailable)
    #expect(FanInventory(rawCount: -1) == .unavailable)
    #expect(FanInventory(rawCount: 1.5) == .unavailable)
    #expect(FanInventory(rawCount: 17) == .unavailable)
    #expect(FanInventory(rawCount: 0) == .passive)
    #expect(FanInventory(rawCount: 2) == .fans(2))
}

@Test func smcDecodingChecksTypesLengthsSignednessAndFiniteValues() {
    func decode(_ type: UInt32, _ bytes: [UInt8]) -> Double? {
        var value = Double.nan
        let status = bytes.withUnsafeBufferPointer {
            mm_smc_decode_number(type, $0.baseAddress, UInt32($0.count), &value)
        }
        if status != 0 { #expect(value.isNaN); return nil }
        return value
    }
    #expect(decode(0x73703738, [0x2a, 0x80]) == 42.5)
    #expect(decode(0x73703738, [0xff, 0x80]) == -0.5)
    #expect(decode(0x66706532, [0x1f, 0x40]) == 2000)
    #expect(decode(0x66706532, [0, 0]) == 0)
    #expect(decode(0x666c7420, [0, 0, 0x28, 0x42]) == 42)
    #expect(decode(0x666c7420, [0, 0, 0x80, 0x7f]) == nil)
    #expect(decode(0x75693820, [2]) == 2)
    #expect(decode(0x75693136, [1, 0]) == 256)
    #expect(decode(0x75693332, [0, 0, 1, 0]) == 256)
    #expect(decode(0x75693332, [0xff, 0xff, 0xff, 0xff]) == 4294967295)
    #expect(decode(0x73703738, [1]) == nil)
    #expect(decode(0xdeadbeef, [0, 0]) == nil)
}

@Test func sensorCatalogUsesOnlyKnownChipAndDoesNotInventMissingReadings() {
    let catalog = SensorCatalog(processor: "Apple M4 Pro")
    #expect(catalog.supported)
    #expect(SensorCatalog(processor: "Apple M4").supported)
    #expect(SensorCatalog(processor: "Apple M5 Pro").supported)
    let snapshot = HardwareSensorSnapshot(uptime: 1, fans: .fans(1), readings: [
        HardwareSensorReading(sensor: .init(key: "TCMb", kind: .temperature), rawValue: 60),
        HardwareSensorReading(sensor: .init(key: "Tg1U", kind: .temperature), rawValue: 40),
        HardwareSensorReading(sensor: .init(key: "Tg1k", kind: .temperature), rawValue: 50),
        HardwareSensorReading(sensor: .init(key: "Tg0K", kind: .temperature), rawValue: nil),
        HardwareSensorReading(sensor: .init(key: "F0Ac", kind: .fan), rawValue: 0)
    ], catalog: catalog)
    #expect(snapshot.cpuTemperature == 60)
    #expect(snapshot.gpuTemperature == 45)
    #expect(snapshot.availableGPUCount == 2)
    #expect(snapshot.stale().cpuTemperature == nil)
    #expect(snapshot.stale().gpuTemperature == nil)
    #expect(snapshot.stale().readings.allSatisfy { $0.value == nil })
}

@MainActor @Test func temperatureUnitPersistsAndConvertsOnlyForDisplay() throws {
    let suite = "SensorUnitTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = PreferencesStore(defaults: defaults)
    #expect(store.temperatureUnit == .celsius)
    store.temperatureUnit = .fahrenheit
    #expect(PreferencesStore(defaults: defaults).temperatureUnit == .fahrenheit)
    #expect(TemperatureUnit.fahrenheit.convert(0) == 32)
    #expect(TemperatureUnit.fahrenheit.convert(100) == 212)
    #expect(TemperatureUnit.celsius.convert(60) == 60)
}

@MainActor @Test func sensorOnlySnapshotExpiresAndSleepClearsValues() async {
    struct Sampler: MetricsSampling {
        func reset() async {}
        func sample() async -> MetricsSnapshot {
            MetricsSnapshot(uptime: 10, readings: [:], sensors: HardwareSensorSnapshot(
                uptime: 10, fans: .fans(1), readings: [
                    HardwareSensorReading(sensor: .init(key: "TCMb", kind: .temperature), rawValue: 60),
                    HardwareSensorReading(sensor: .init(key: "F0Ac", kind: .fan), rawValue: 1000)
                ], catalog: SensorCatalog(processor: "Apple M4 Pro")))
        }
    }
    let service = MetricsService(sampler: Sampler(), now: { 10 })
    await service.collect()
    #expect(service.snapshot.sensors.cpuTemperature == 60)
    service.checkFreshness(now: 16)
    #expect(service.snapshot.sensors.isStale)
    #expect(service.snapshot.sensors.cpuTemperature == nil)
    await service.collect()
    service.setSuspended(true)
    #expect(service.snapshot.sensors.readings.allSatisfy { $0.value == nil })
}

@Test func processorIdentityRequiresExactGenerationAndVariant() {
    for generation in AppleSiliconIdentity.Generation.allCases {
        for variant in AppleSiliconIdentity.Variant.allCases {
            let suffix = variant == .base ? "" : " \(variant.rawValue)"
            let identity = AppleSiliconIdentity(processor: "Apple M\(generation.rawValue)\(suffix)")
            #expect(identity?.generation == generation && identity?.variant == variant)
            #expect(SensorCatalog(processor: "Apple M\(generation.rawValue)\(suffix)").supported ==
                    !(variant == .ultra && (generation == .m4 || generation == .m6)))
        }
    }
    for invalid in ["", "Apple M10", "Apple M1 Pro Max", "Apple M7", "Apple M04 Pro", "Apple M4 pro", " Apple M4 Pro", "Apple  M4 Pro"] {
        #expect(AppleSiliconIdentity(processor: invalid) == nil)
    }
}

// These fixtures describe the pinned Stats catalog, not physical compatibility.
@Test func documentedSensorCatalogMappings() {
    let fixtures: [(Int, [String], [String])] = [
        (1, "Tp09 Tp0T Tp01 Tp05 Tp0D Tp0H Tp0L Tp0P Tp0X Tp0b".components(separatedBy: " "), "Tg05 Tg0D Tg0L Tg0T".components(separatedBy: " ")),
        (2, "Tp1h Tp1t Tp1p Tp1l Tp01 Tp05 Tp09 Tp0D Tp0X Tp0b Tp0f Tp0j".components(separatedBy: " "), "Tg0f Tg0j".components(separatedBy: " ")),
        (3, "Te05 Te0L Te0P Te0S Tf04 Tf09 Tf0A Tf0B Tf0D Tf0E Tf44 Tf49 Tf4A Tf4B Tf4D Tf4E".components(separatedBy: " "), "Tf14 Tf18 Tf19 Tf1A Tf24 Tf28 Tf29 Tf2A".components(separatedBy: " ")),
        (4, "Te05 Te0S Te09 Te0H Tp01 Tp05 Tp09 Tp0D Tp0V Tp0Y Tp0b Tp0e".components(separatedBy: " "), "Tg0G Tg0H Tg0K Tg0L Tg0d Tg0e Tg0j Tg0k".components(separatedBy: " ")),
        (5, "Tp00 Tp04 Tp08 Tp0C Tp0G Tp0K Tp0O Tp0R Tp0U Tp0X Tp0a Tp0d Tp0g Tp0j Tp0m Tp0p Tp0u Tp0y".components(separatedBy: " "), "Tg0U Tg0X Tg0d Tg0g Tg0j Tg1Y Tg1c Tg1g".components(separatedBy: " ")),
        (6, "Tp0j Tp0g Tp09 Tp07 Tp0m Tp0L Tp0I Tp0d Tp0E Tp0G Tp0b Tp05 Te07 Te08 Te09 Te0c Te0h Te0i".components(separatedBy: " "), "Tg1e Tg0d Tg0c Tg0b Tg1c Tg1d Tg07 Tg1f Tg09 Tg0a Tg1g Tg1h".components(separatedBy: " ")),
    ]
    for (generation, cpu, gpu) in fixtures {
        for variant in AppleSiliconIdentity.Variant.allCases {
            let suffix = variant == .base ? "" : " \(variant.rawValue)"
            let catalog = SensorCatalog(processor: "Apple M\(generation)\(suffix)")
            if variant == .ultra && (generation == 4 || generation == 6) {
                #expect(!catalog.supported)
                continue
            }
            let localDie = generation == 4 && variant == .pro
            #expect(catalog.cpuKeys == (localDie ? ["TCMb"] : cpu))
            var expectedGPU = gpu
            if generation == 4 && variant != .base { expectedGPU.replaceSubrange(0..<2, with: ["Tg1U", "Tg1k"]) }
            #expect(catalog.gpuKeys == expectedGPU)
            #expect(catalog.profile?.cpu.aggregation == (localDie ? .dieReading : .coreMean))
            #expect(catalog.profile?.gpu.aggregation == .coreMean)
            #expect(Set(catalog.cpuKeys).count == catalog.cpuKeys.count)
            #expect(Set(catalog.gpuKeys).count == catalog.gpuKeys.count)
        }
    }
}

@Test func duplicatedReadingsDoNotWeightTemperatureMean() {
    let catalog = SensorCatalog(processor: "Apple M1")
    let readings = [
        HardwareSensorReading(sensor: .init(key: "Tp09", kind: .temperature), rawValue: 40),
        HardwareSensorReading(sensor: .init(key: "Tp09", kind: .temperature), rawValue: 40),
        HardwareSensorReading(sensor: .init(key: "Tp0T", kind: .temperature), rawValue: 80),
        HardwareSensorReading(sensor: .init(key: "Tp01", kind: .temperature), rawValue: 121)
    ]
    let snapshot = HardwareSensorSnapshot(uptime: 1, fans: .passive, readings: readings, catalog: catalog)
    #expect(snapshot.cpuTemperature == 60)
}
