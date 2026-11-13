import Foundation

/// Exact identities are separate from profiles: recognizing a chip does not imply sensor support.
public struct AppleSiliconIdentity: Equatable, Hashable, Sendable {
    public enum Generation: Int, CaseIterable, Sendable { case m1 = 1, m2, m3, m4, m5, m6 }
    public enum Variant: String, CaseIterable, Sendable { case base, pro = "Pro", max = "Max", ultra = "Ultra" }
    public let generation: Generation
    public let variant: Variant

    public init?(processor: String) {
        let parts = processor.split(separator: " ", omittingEmptySubsequences: false)
        guard (parts.count == 2 || parts.count == 3), parts[0] == "Apple",
              parts[1].count == 2, parts[1].first == "M",
              let number = Int(parts[1].dropFirst()), let generation = Generation(rawValue: number) else { return nil }
        let variant: Variant
        if parts.count == 2 { variant = .base }
        else if let parsed = Variant(rawValue: String(parts[2])), parsed != .base { variant = parsed }
        else { return nil }
        self.generation = generation; self.variant = variant
    }
}

public struct SensorProfile: Equatable, Sendable {
    public enum Role: Sendable { case cpuDieAverage, gpuCore }
    public enum Aggregation: Sendable { case dieReading, coreMean, coreMaximum }
    public struct Group: Equatable, Sendable {
        public let role: Role
        public let aggregation: Aggregation
        public let keys: [String]
        public let provenance: String
    }
    public let version: Int
    public let cpu: Group
    public let gpu: Group
}

public struct SensorCatalog: Equatable, Sendable {
    public let identity: AppleSiliconIdentity?
    public let profile: SensorProfile?
    public var cpuKeys: [String] { profile?.cpu.keys ?? [] }
    public var gpuKeys: [String] { profile?.gpu.keys ?? [] }
    public var temperatureKeys: [String] { cpuKeys + gpuKeys }
    public var supported: Bool { profile != nil }

    public init(processor: String) {
        identity = AppleSiliconIdentity(processor: processor)
        // Only M4 Pro has been inventoried locally. TCMb is the die average, not TCMz maximum.
        if identity?.generation == .m4 && identity?.variant == .pro {
            profile = SensorProfile(version: 1,
                cpu: .init(role: .cpuDieAverage, aggregation: .dieReading, keys: ["TCMb"], provenance: "Local M4 Pro inventory"),
                gpu: .init(role: .gpuCore, aggregation: .coreMean,
                           keys: ["Tg1U", "Tg1k", "Tg0K", "Tg0L", "Tg0d", "Tg0e", "Tg0j", "Tg0k"],
                           provenance: "Stats mapping, checked against local M4 Pro inventory"))
        } else { profile = nil }
    }

    public static func current() -> Self {
        var length = 0
        guard sysctlbyname("machdep.cpu.brand_string", nil, &length, nil, 0) == 0,
              length > 0, length < 1024 else { return Self(processor: "") }
        var bytes = [CChar](repeating: 0, count: length)
        guard sysctlbyname("machdep.cpu.brand_string", &bytes, &length, nil, 0) == 0 else {
            return Self(processor: "")
        }
        let name = String(decoding: bytes.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return Self(processor: name.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

public enum TemperatureUnit: String, CaseIterable, Sendable {
    case celsius, fahrenheit
    public var symbol: String { self == .celsius ? "°C" : "°F" }
    public func convert(_ celsius: Double) -> Double {
        self == .celsius ? celsius : celsius * 9 / 5 + 32
    }
}
