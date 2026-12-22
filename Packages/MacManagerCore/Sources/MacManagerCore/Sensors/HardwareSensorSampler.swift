import MMHardware

public struct HardwareSensorSnapshot: Sendable {
    public let uptime: Double
    public let fans: FanInventory
    public let readings: [HardwareSensorReading]
    public let catalog: SensorCatalog
    public let isStale: Bool
    public let isSampled: Bool
    /// The sample attempted CPU and GPU temperatures and fan inventory.
    public let isTemperatureAndFanSample: Bool
    public let powerWatts: Double?
    public let dcInPowerWatts: Double?

    public init(uptime: Double, fans: FanInventory, readings: [HardwareSensorReading],
                catalog: SensorCatalog = SensorCatalog(processor: ""), isStale: Bool = false,
                powerWatts: Double? = nil, dcInPowerWatts: Double? = nil,
                isSampled: Bool = true, isTemperatureAndFanSample: Bool = false) {
        self.uptime = uptime; self.fans = fans; self.readings = readings
        self.catalog = catalog; self.isStale = isStale
        self.isSampled = isSampled
        self.isTemperatureAndFanSample = isTemperatureAndFanSample
        self.powerWatts = powerWatts
        self.dcInPowerWatts = dcInPowerWatts
    }

    public static let empty = Self(uptime: 0, fans: .unavailable, readings: [], isSampled: false)
    public var hasValues: Bool { readings.contains { $0.value != nil } }
    public var cpuTemperature: Double? { aggregate(catalog.profile?.cpu) }
    public var gpuTemperature: Double? { aggregate(catalog.profile?.gpu) }
    public var availableGPUCount: Int {
        Set(readings.filter { $0.sensor.kind == .temperature && catalog.gpuKeys.contains($0.sensor.key) && $0.value != nil }.map(\.sensor.key)).count
    }
    /// Returns the highest valid RPM across the active fan inventory, or nil if unavailable, passive, or stale.
    public var fastestFanRPM: Double? {
        guard !isStale, case .fans(let count) = fans, (1...16).contains(count) else { return nil }
        let expectedKeys = Set((0..<count).map { "F\(String($0, radix: 16, uppercase: true))Ac" })
        return readings.compactMap { reading -> Double? in
            guard reading.sensor.kind == .fan,
                  expectedKeys.contains(reading.sensor.key),
                  let value = reading.value else { return nil }
            return value
        }.max()
    }
    private func aggregate(_ group: SensorProfile.Group?) -> Double? {
        guard !isStale, let group else { return nil }
        let values = Array(Set(group.keys)).sorted().compactMap { key in
            readings.first { $0.sensor.kind == .temperature && $0.sensor.key == key && $0.value != nil }?.value
        }
        guard !values.isEmpty else { return nil }
        switch group.aggregation {
        case .dieReading: return values.first
        case .coreMean: return values.reduce(0, +) / Double(values.count)
        case .coreMaximum: return values.max()
        }
    }
    public func stale() -> Self {
        Self(uptime: uptime, fans: fans, readings: readings.map {
            HardwareSensorReading(sensor: $0.sensor, rawValue: nil)
        }, catalog: catalog, isStale: true, isSampled: isSampled, isTemperatureAndFanSample: isTemperatureAndFanSample)
    }
}

// Explicit temperature keys are supplied by a model-specific catalog. Never infer
// CPU/GPU meaning from an arbitrary SMC prefix. No background timer is created here.
public actor HardwareSensorSampler {
    private let reader: any SMCReading
    private var connection: UInt32 = 0
    private var metadata: [UInt32: MMSMCKeyInfo] = [:]
    private var codes: [String: UInt32] = [:]
    private var cachedCatalog: SensorCatalog?
    // Missing metadata is retried after a bounded number of requested samples.
    private var retryAfter: [UInt32: Int] = [:]
    private var sortedKeys: [String] = []
    public init() { reader = SystemSMCReader() }
    init(reader: any SMCReading) { self.reader = reader }
    deinit { if connection != 0 { reader.close(connection) } }

    public func reset() {
        if connection != 0 { reader.close(connection) }
        connection = 0
        metadata.removeAll()
        retryAfter.removeAll()
    }

    public func sample(catalog: SensorCatalog, request: MetricSamplingRequest = .full) -> HardwareSensorSnapshot {
        let uptime = MetricsTime.now()
        if cachedCatalog != catalog {
            cachedCatalog = catalog
            sortedKeys = Array(Set(catalog.temperatureKeys)).sorted()
            codes.removeAll()
            metadata.removeAll()
            retryAfter.removeAll()
        }
        let keys = sortedKeys.filter { (request.cpuTemperature && catalog.cpuKeys.contains($0)) || (request.gpuTemperature && catalog.gpuKeys.contains($0)) }
        let requested = request.cpuTemperature || request.gpuTemperature || request.fans || request.kinds.contains(.power)
        let isTemperatureAndFanSample = request.cpuTemperature && request.gpuTemperature && request.fans
        func codeForKey(_ key: String) -> UInt32? {
            let bytes = Array(key.utf8)
            guard bytes.count == 4, bytes.allSatisfy({ $0 >= 32 && $0 <= 126 }) else { return nil }
            return bytes.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        }
        var candidates = keys
        if request.fans { candidates.append("FNum") }
        if request.kinds.contains(.power) {
            candidates.append(SensorCatalog.systemPowerKey)
            candidates.append(SensorCatalog.dcInPowerKey)
        }
        var deferred: Set<UInt32> = []
        for code in Set(candidates.compactMap(codeForKey)) {
            if let remaining = retryAfter[code], remaining > 0 {
                deferred.insert(code); retryAfter[code] = remaining - 1
            }
        }
        guard !candidates.isEmpty else {
            reset()
            return HardwareSensorSnapshot(uptime: uptime, fans: .unavailable, readings: [], catalog: catalog,
                                          isSampled: requested)
        }
        guard candidates.contains(where: { key in codeForKey(key).map { !deferred.contains($0) } ?? false }) else {
            return HardwareSensorSnapshot(uptime: uptime, fans: .unavailable, readings: keys.map {
                HardwareSensorReading(sensor: .init(key: $0, kind: .temperature), rawValue: nil)
            }, catalog: catalog, isTemperatureAndFanSample: isTemperatureAndFanSample)
        }
        guard connection != 0 || reader.open(&connection) == 0 else {
            connection = 0
            return HardwareSensorSnapshot(uptime: uptime, fans: .unavailable, readings: keys.map {
                HardwareSensorReading(sensor: .init(key: $0, kind: .temperature), rawValue: nil)
            }, catalog: catalog, isTemperatureAndFanSample: isTemperatureAndFanSample)
        }
        var successfulReads = 0
        defer {
            if successfulReads == 0, connection != 0 {
                reader.close(connection); connection = 0; metadata.removeAll()
            }
        }
        func read(_ key: String) -> Double? {
            let code: UInt32
            if let cached = codes[key] { code = cached }
            else {
                let bytes = Array(key.utf8)
                guard bytes.count == 4, bytes.allSatisfy({ $0 >= 32 && $0 <= 126 }) else { return nil }
                code = bytes.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                codes[key] = code
            }
            if deferred.contains(code) { return nil }
            // Fan keys are discovered after FNum and have the same bounded retry policy.
            if !candidates.contains(key), let remaining = retryAfter[code], remaining > 0 {
                retryAfter[code] = remaining - 1
                return nil
            }
            var info = metadata[code] ?? MMSMCKeyInfo()
            var value = Double.nan
            let result = reader.read(connection, key: code, info: &info, value: &value)
            // Metadata is rediscovered after any failure. Only a key without usable metadata is
            // deferred; a failed read of a known key is retried with the next sample.
            metadata[code] = result == 0 ? info : nil
            guard result == 0 else {
                if info.length == 0 { retryAfter[code] = 29 }
                return nil
            }
            retryAfter[code] = nil
            successfulReads += 1
            return value
        }
        let power = request.kinds.contains(.power) ? read(SensorCatalog.systemPowerKey).flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } : nil
        let dcInPower = request.kinds.contains(.power) ? read(SensorCatalog.dcInPowerKey).flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } : nil
        let fans = FanInventory(rawCount: request.fans ? read("FNum") : nil)
        var readings = keys.map {
            HardwareSensorReading(sensor: .init(key: $0, kind: .temperature), rawValue: read($0))
        }
        if case .fans(let count) = fans {
            for index in 0..<count {
                let key = "F\(String(index, radix: 16, uppercase: true))Ac"
                readings.append(HardwareSensorReading(sensor: .init(key: key, kind: .fan), rawValue: read(key)))
            }
        }
        return HardwareSensorSnapshot(uptime: uptime, fans: fans, readings: readings, catalog: catalog,
                                      powerWatts: power, dcInPowerWatts: dcInPower,
                                      isTemperatureAndFanSample: isTemperatureAndFanSample)
    }
}
