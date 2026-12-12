import Foundation

// MARK: - Pure logic (testable)

public enum SensorGroupID: String, CaseIterable, Sendable {
    case cpuP = "CPU P-cores"
    case cpuE = "CPU E-cores"
    case gpu = "GPU"
    case ssd = "SSD"
    case battery = "Battery"
    case chassis = "Chassis"
}

public struct SensorGroup: Sendable, Identifiable {
    public var id: SensorGroupID { group }
    public let group: SensorGroupID
    public let average: Double
    public let maximum: Double
    public let count: Int
}

public enum SensorGrouping {
    public static let validRange: ClosedRange<Double> = 15.0...120.0

    /// Maps an SMC key to a curated group. Returns nil for ignored keys (e.g. Tf* virtual outliers).
    public static func group(forKey key: String) -> SensorGroupID? {
        guard key.count == 4 else { return nil }
        if key.hasPrefix("Tp") { return .cpuP }
        if key.hasPrefix("Te") { return .cpuE }
        if key.hasPrefix("Tg") { return .gpu }
        if key == "TH0a" || key == "TH0b" { return .ssd }
        if ["TB0T", "TB1T", "TB2T"].contains(key) { return .battery }
        if key == "Ts0P" || key == "Ts1P" { return .chassis }
        return nil
    }

    public static func isValid(_ value: Double) -> Bool {
        value.isFinite && validRange.contains(value)
    }

    public static func groups(from readings: [(key: String, value: Double)]) -> [SensorGroup] {
        var buckets: [SensorGroupID: [Double]] = [:]
        for r in readings {
            guard let g = group(forKey: r.key), isValid(r.value) else { continue }
            buckets[g, default: []].append(r.value)
        }
        return SensorGroupID.allCases.compactMap { id in
            guard let v = buckets[id], !v.isEmpty else { return nil }
            return SensorGroup(group: id, average: v.reduce(0, +) / Double(v.count), maximum: v.max()!, count: v.count)
        }
    }
}

public enum ThermaFormat {
    public static func temp(_ v: Double) -> String { String(format: "%.0f°", v) }
    public static func rpm(_ v: Double) -> String { String(format: "%.0f", v) }
    public static func menuBarTitle(cpuMax: Double?, avgRPM: Double?) -> String {
        var parts: [String] = []
        if let c = cpuMax { parts.append(temp(c)) }
        if let r = avgRPM { parts.append(rpm(r)) }
        return parts.isEmpty ? "—" : parts.joined(separator: " ")
    }
    /// Fraction of [min, max] covered by actual, clamped to 0...1.
    public static func fanFraction(actual: Double, min: Double, max: Double) -> Double {
        guard max > 0 else { return 0 }
        let lo = Swift.min(min, max)
        guard max > lo else { return 0 }
        return Swift.min(1, Swift.max(0, (actual - lo) / (max - lo)))
    }
}

// MARK: - Snapshot types

public enum FanMode: String, Sendable { case auto, forced, unknown }

public struct FanStatus: Sendable, Identifiable {
    public var id: Int { index }
    public let index: Int
    public let actualRPM: Double
    public let minRPM: Double
    public let maxRPM: Double
    public let targetRPM: Double?
    public let mode: FanMode
}

public struct SensorSnapshot: Sendable {
    public let date: Date
    public let groups: [SensorGroup]
    public let fans: [FanStatus]
    public let thermalState: String
    public let battery: BatteryInfo?
    public let smart: NVMeSMARTInfo?
    public let error: String?

    public var cpuMax: Double? {
        groups.filter { $0.group == .cpuP || $0.group == .cpuE }.map(\.maximum).max()
    }
    public var avgRPM: Double? {
        fans.isEmpty ? nil : fans.map(\.actualRPM).reduce(0, +) / Double(fans.count)
    }
    public func group(_ id: SensorGroupID) -> SensorGroup? { groups.first { $0.group == id } }

    public static let empty = SensorSnapshot(
        date: .distantPast, groups: [], fans: [], thermalState: "unknown",
        battery: nil, smart: nil, error: nil)
}

// MARK: - Monitor (strictly read-only)

public actor Monitor {
    private var client: SMCClient?
    private var tempKeys: [String]?
    private var lastSMART: NVMeSMARTInfo?
    private var lastSMARTMonotonic: TimeInterval?
    private var lastBattery: BatteryInfo?
    private let smartInterval: TimeInterval

    public init(smartInterval: TimeInterval = 60) {
        self.smartInterval = smartInterval
    }

    public func snapshot() -> SensorSnapshot {
        var errorText: String?
        if client == nil {
            do { client = try SMCClient() } catch { errorText = "\(error)" }
        }
        var groups: [SensorGroup] = []
        var fans: [FanStatus] = []
        if let activeClient = client {
            var connectionLost = false
            if tempKeys == nil || tempKeys?.isEmpty == true {
                do {
                    let all = try activeClient.enumerateAllKeyNames()
                    let filtered = all.filter { SensorGrouping.group(forKey: $0) != nil }
                    if !filtered.isEmpty { tempKeys = filtered }
                } catch SMCError.callFailed(let key, let kr) {
                    connectionLost = true
                    errorText = SMCError.callFailed(key: key, kernReturn: kr).description
                } catch {
                    // leave tempKeys nil so next tick retries
                }
            }
            if !connectionLost {
                var readings: [(key: String, value: Double)] = []
                for k in tempKeys ?? [] {
                    do {
                        let r = try activeClient.readKey(k)
                        if (r.dataType == "flt " || r.dataType == "sp78"), let v = r.doubleValue {
                            readings.append((k, v))
                        }
                    } catch SMCError.callFailed(let key, let kr) {
                        connectionLost = true
                        errorText = SMCError.callFailed(key: key, kernReturn: kr).description
                        break
                    } catch {
                        continue
                    }
                }
                groups = SensorGrouping.groups(from: readings)
                if !connectionLost {
                    let report = activeClient.readFanReport()
                    fans = report.fans.compactMap { f in
                        guard let a = f.actualRPM?.doubleValue else { return nil }
                        let mode: FanMode
                        switch f.mode?.intValue {
                        case 0: mode = .auto
                        case .some: mode = .forced
                        case nil: mode = .unknown
                        }
                        return FanStatus(
                            index: f.index, actualRPM: a,
                            minRPM: f.minRPM?.doubleValue ?? 0, maxRPM: f.maxRPM?.doubleValue ?? 0,
                            targetRPM: f.targetRPM?.doubleValue, mode: mode)
                    }
                }
            }
            if connectionLost {
                client = nil
            }
        }
        let monoNow = MonotonicClock.now()
        if lastSMARTMonotonic == nil || monoNow - lastSMARTMonotonic! >= smartInterval {
            lastSMART = SystemMaintenance.readNVMeSMART().first
            lastBattery = SystemMaintenance.readBatteryInfo()
            lastSMARTMonotonic = monoNow
        }
        return SensorSnapshot(
            date: Date(), groups: groups, fans: fans,
            thermalState: SystemMaintenance.thermalStateName(),
            battery: lastBattery, smart: lastSMART, error: errorText)
    }
}
