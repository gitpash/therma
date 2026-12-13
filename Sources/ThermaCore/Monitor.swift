import Foundation

// MARK: - Pure logic (testable)

public enum SensorGroupID: String, CaseIterable, Sendable {
    case cpuP = "CPU P-cores"
    case cpuE = "CPU E-cores"
    case gpu = "GPU"
    case ssd = "SSD"
    case battery = "Battery"
    case chassis = "Chassis"
    /// Generic fallback bucket for Macs where no curated key matched (see `SensorKeySelection`).
    case other = "Other"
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

    public static func groups(
        from readings: [(key: String, value: Double)], fallback: SensorGroupID? = nil
    ) -> [SensorGroup] {
        var buckets: [SensorGroupID: [Double]] = [:]
        for r in readings {
            guard let g = group(forKey: r.key) ?? fallback, isValid(r.value) else { continue }
            buckets[g, default: []].append(r.value)
        }
        return SensorGroupID.allCases.compactMap { id in
            guard let v = buckets[id], !v.isEmpty else { return nil }
            return SensorGroup(group: id, average: v.reduce(0, +) / Double(v.count), maximum: v.max()!, count: v.count)
        }
    }
}

/// Pure helpers for choosing which SMC keys to poll.
public enum SensorKeySelection {
    /// Keys that map to a curated group (CPU/GPU/SSD/battery/chassis).
    public static func curated(from keys: [String]) -> [String] {
        keys.filter { SensorGrouping.group(forKey: $0) != nil }
    }

    /// Candidates for the generic fallback: `T*` keys, excluding the `Tf*` virtual outliers.
    public static func isGenericCandidate(_ key: String) -> Bool {
        key.utf8.count == 4 && key.hasPrefix("T") && !key.hasPrefix("Tf")
    }

    /// Keeps the candidates whose current reading is a plausible temperature (15...120 °C, flt/sp78).
    public static func generic(from keys: [String], read: (String) -> (type: String, value: Double?)?) -> [String] {
        keys.filter(isGenericCandidate).filter { k in
            guard let r = read(k), r.type == "flt " || r.type == "sp78", let v = r.value else { return false }
            return SensorGrouping.isValid(v)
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
        groups.filter { $0.group == .cpuP || $0.group == .cpuE || $0.group == .other }.map(\.maximum).max()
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
    private var genericKeys = false
    private var lastEnumerationAttempt: TimeInterval?
    /// How long a "no usable temperature keys" result is cached before enumerating ~2400 SMC keys again.
    private let enumerationRetryInterval: TimeInterval = 60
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
            let monoNow = MonotonicClock.now()
            let retryDue = lastEnumerationAttempt.map { monoNow - $0 >= enumerationRetryInterval } ?? true
            if (tempKeys == nil || tempKeys?.isEmpty == true) && retryDue {
                lastEnumerationAttempt = monoNow
                do {
                    let all = try activeClient.enumerateAllKeyNames()
                    var chosen = SensorKeySelection.curated(from: all)
                    var generic = false
                    if chosen.isEmpty {
                        chosen = SensorKeySelection.generic(from: all) { key in
                            (try? activeClient.readKey(key)).map { ($0.dataType, $0.doubleValue) }
                        }
                        generic = !chosen.isEmpty
                    }
                    // An empty result stays cached (negative) until the retry interval elapses.
                    if !chosen.isEmpty { tempKeys = chosen; genericKeys = generic }
                } catch SMCError.callFailed(let key, let kr) {
                    connectionLost = true
                    errorText = SMCError.callFailed(key: key, kernReturn: kr).description
                } catch {
                    // retried after `enumerationRetryInterval`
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
                groups = SensorGrouping.groups(from: readings, fallback: genericKeys ? .other : nil)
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
                lastEnumerationAttempt = nil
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
