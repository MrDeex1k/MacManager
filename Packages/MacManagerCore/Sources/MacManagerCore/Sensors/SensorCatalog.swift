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
    public enum Role: Sendable { case cpuDieAverage, cpuCore, gpuCore }
    public enum Aggregation: String, Sendable { case dieReading, coreMean, coreMaximum }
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
    public static let systemPowerKey = "PSTR"
    public static let dcInPowerKey = "PD0R"
    public let identity: AppleSiliconIdentity?
    public let profile: SensorProfile?
    public var cpuKeys: [String] { profile?.cpu.keys ?? [] }
    public var gpuKeys: [String] { profile?.gpu.keys ?? [] }
    public var temperatureKeys: [String] { cpuKeys + gpuKeys }
    public var supported: Bool { profile != nil }

    public init(processor: String) {
        identity = AppleSiliconIdentity(processor: processor)
        guard let identity, !(identity.variant == .ultra && (identity.generation == .m4 || identity.generation == .m6)) else {
            profile = nil
            return
        }
        let localDie = identity.generation == .m4 && identity.variant == .pro
        let provenance = "Stats 4a19950ecb3f60db2bffc261fe459f8f63a54224; mapping only"
        profile = SensorProfile(version: 2,
            cpu: .init(role: localDie ? .cpuDieAverage : .cpuCore,
                       aggregation: localDie ? .dieReading : .coreMean,
                       keys: localDie ? ["TCMb"] : Self.keys(identity.generation.rawValue, .cpu, identity.variant),
                       provenance: localDie ? "Local M4 Pro inventory" : provenance),
            gpu: .init(role: .gpuCore, aggregation: .coreMean,
                       keys: Self.keys(identity.generation.rawValue, .gpu, identity.variant),
                       provenance: localDie ? "Stats mapping, checked against local M4 Pro inventory" : provenance))
    }

    private enum Component { case cpu, gpu }
    // Stats Modules/Sensors/values.swift and Kit/plugins/SystemKit.swift at the pinned revision.
    private static func keys(_ generation: Int, _ component: Component, _ variant: AppleSiliconIdentity.Variant) -> [String] {
        switch (generation, component) {
        case (1, .cpu): return ["Tp09", "Tp0T", "Tp01", "Tp05", "Tp0D", "Tp0H", "Tp0L", "Tp0P", "Tp0X", "Tp0b"]
        case (1, .gpu): return ["Tg05", "Tg0D", "Tg0L", "Tg0T"]
        case (2, .cpu): return ["Tp1h", "Tp1t", "Tp1p", "Tp1l", "Tp01", "Tp05", "Tp09", "Tp0D", "Tp0X", "Tp0b", "Tp0f", "Tp0j"]
        case (2, .gpu): return ["Tg0f", "Tg0j"]
        case (3, .cpu): return ["Te05", "Te0L", "Te0P", "Te0S", "Tf04", "Tf09", "Tf0A", "Tf0B", "Tf0D", "Tf0E", "Tf44", "Tf49", "Tf4A", "Tf4B", "Tf4D", "Tf4E"]
        case (3, .gpu): return ["Tf14", "Tf18", "Tf19", "Tf1A", "Tf24", "Tf28", "Tf29", "Tf2A"]
        case (4, .cpu): return ["Te05", "Te0S", "Te09", "Te0H", "Tp01", "Tp05", "Tp09", "Tp0D", "Tp0V", "Tp0Y", "Tp0b", "Tp0e"]
        case (5, .cpu): return ["Tp00", "Tp04", "Tp08", "Tp0C", "Tp0G", "Tp0K", "Tp0O", "Tp0R", "Tp0U", "Tp0X", "Tp0a", "Tp0d", "Tp0g", "Tp0j", "Tp0m", "Tp0p", "Tp0u", "Tp0y"]
        case (5, .gpu): return ["Tg0U", "Tg0X", "Tg0d", "Tg0g", "Tg0j", "Tg1Y", "Tg1c", "Tg1g"]
        case (6, .cpu): return ["Tp0j", "Tp0g", "Tp09", "Tp07", "Tp0m", "Tp0L", "Tp0I", "Tp0d", "Tp0E", "Tp0G", "Tp0b", "Tp05", "Te07", "Te08", "Te09", "Te0c", "Te0h", "Te0i"]
        case (6, .gpu): return ["Tg1e", "Tg0d", "Tg0c", "Tg0b", "Tg1c", "Tg1d", "Tg07", "Tg1f", "Tg09", "Tg0a", "Tg1g", "Tg1h"]
        case (4, .gpu): return (variant == .base ? ["Tg0G", "Tg0H"] : ["Tg1U", "Tg1k"]) + ["Tg0K", "Tg0L", "Tg0d", "Tg0e", "Tg0j", "Tg0k"]
        default: return []
        }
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
