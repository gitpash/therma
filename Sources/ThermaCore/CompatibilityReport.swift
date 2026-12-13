import Foundation

/// Minimal read-only view of an SMC for report building (real client or a test fake).
public protocol SMCKeySource {
    func allKeyNames() throws -> [String]
    func read(_ key: String) -> SMCKeyReading?
}

extension SMCClient: SMCKeySource {
    public func allKeyNames() throws -> [String] { try enumerateAllKeyNames() }
    public func read(_ key: String) -> SMCKeyReading? { try? readKey(key) }
}

/// Machine facts that do not come from the SMC. Deliberately excludes serials, hostnames, usernames, disk models.
public struct ReportEnvironment: Equatable, Sendable {
    public var model: String
    public var arch: String
    public var macOS: String
    public var thermalState: String
    public var batteryPresent: Bool
    public var smartPresent: Bool
    public init(model: String, arch: String, macOS: String, thermalState: String, batteryPresent: Bool, smartPresent: Bool) {
        self.model = model; self.arch = arch; self.macOS = macOS; self.thermalState = thermalState
        self.batteryPresent = batteryPresent; self.smartPresent = smartPresent
    }

    public static func current() -> ReportEnvironment {
        var u = utsname()
        uname(&u)
        let arch = withUnsafeBytes(of: &u.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return ReportEnvironment(
            model: SystemMaintenance.hardwareModel(), arch: arch,
            macOS: "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)",
            thermalState: SystemMaintenance.thermalStateName(),
            batteryPresent: SystemMaintenance.readBatteryInfo() != nil,
            smartPresent: !SystemMaintenance.readNVMeSMART().isEmpty)
    }
}

public struct CompatibilityReport: Codable, Equatable, Sendable {
    public struct KeyFact: Codable, Equatable, Sendable {
        public var key: String
        public var type: String
        public var size: Int
        public var value: String?
    }
    public struct FanFact: Codable, Equatable, Sendable {
        public var index: Int
        public var ac: KeyFact?
        public var mn: KeyFact?
        public var mx: KeyFact?
        public var tg: KeyFact?
        public var md: KeyFact?
        /// Some firmwares expose a lowercase `F{i}md`; only presence is recorded.
        public var lowercaseMdPresent: Bool
    }
    public struct GroupFact: Codable, Equatable, Sendable {
        public var group: String
        public var count: Int
        public var keys: [String]
    }
    public struct UnmatchedKey: Codable, Equatable, Sendable {
        public var key: String
        public var type: String
    }

    public var thermaVersion: String
    public var model: String
    public var arch: String
    public var macOS: String
    public var thermalState: String
    public var totalKeys: Int
    public var fnum: KeyFact?
    public var ftst: KeyFact?
    public var fanStatusKeyPresent: Bool   // "FS! "
    public var fans: [FanFact]
    public var sensorGroups: [GroupFact]
    public var unmatchedTempKeys: [UnmatchedKey]
    public var batteryPresent: Bool
    public var smartPresent: Bool

    public func json() -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (try? enc.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    public func markdown() -> String {
        func f(_ k: KeyFact?) -> String {
            guard let k else { return "—" }
            return "\(k.value ?? "n/a") (\(k.type.trimmingCharacters(in: .whitespaces))/\(k.size))"
        }
        var out = "## Therma compatibility report\n\n"
        out += "- Therma: \(thermaVersion)\n- Model: \(model) (\(arch))\n- macOS: \(macOS)\n- Thermal state: \(thermalState)\n"
        out += "- SMC keys: \(totalKeys)\n- FNum: \(f(fnum))\n- Ftst: \(f(ftst))\n"
        out += "- FS! present: \(fanStatusKeyPresent ? "yes" : "no")\n"
        out += "- Battery: \(batteryPresent ? "present" : "absent"), NVMe SMART: \(smartPresent ? "present" : "absent")\n\n"
        out += "### Fans\n\n"
        if fans.isEmpty { out += "_none reported_\n\n" } else {
            out += "| Fan | Ac | Mn | Mx | Tg | Md | F{i}md |\n|---|---|---|---|---|---|---|\n"
            for fan in fans {
                out += "| \(fan.index) | \(f(fan.ac)) | \(f(fan.mn)) | \(f(fan.mx)) | \(f(fan.tg)) | \(f(fan.md)) | \(fan.lowercaseMdPresent ? "yes" : "no") |\n"
            }
            out += "\n"
        }
        out += "### Matched sensor groups\n\n"
        if sensorGroups.isEmpty { out += "_none_\n\n" } else {
            for g in sensorGroups { out += "- **\(g.group)** (\(g.count)): \(g.keys.joined(separator: ", "))\n" }
            out += "\n"
        }
        out += "### Unmatched T* keys (\(unmatchedTempKeys.count))\n\n"
        out += unmatchedTempKeys.isEmpty ? "_none_\n" : unmatchedTempKeys.map { "\($0.key):\($0.type.trimmingCharacters(in: .whitespaces))" }.joined(separator: ", ") + "\n"
        return out
    }

    /// Markdown followed by the full JSON, ready to paste into an issue.
    public func combined() -> String {
        markdown() + "\n<details><summary>JSON</summary>\n\n```json\n" + json() + "\n```\n\n</details>\n"
    }
}

public enum CompatibilityReportBuilder {
    static func fact(_ r: SMCKeyReading?) -> CompatibilityReport.KeyFact? {
        guard let r else { return nil }
        var value: String?
        if let d = r.doubleValue, d.isFinite { value = String(format: "%g", d) }
        return .init(key: r.key, type: r.dataType, size: Int(r.dataSize), value: value)
    }

    public static func build(source: SMCKeySource, env: ReportEnvironment, version: String = ThermaVersion.current) -> CompatibilityReport {
        let keys = (try? source.allKeyNames()) ?? []
        let fnumReading = source.read("FNum")
        let count = min(fnumReading?.intValue ?? 0, SMCWriteGuard.maxFanIndex + 1)
        var fans: [CompatibilityReport.FanFact] = []
        for i in 0..<max(0, count) {
            fans.append(.init(
                index: i,
                ac: fact(source.read("F\(i)Ac")), mn: fact(source.read("F\(i)Mn")),
                mx: fact(source.read("F\(i)Mx")), tg: fact(source.read("F\(i)Tg")),
                md: fact(source.read("F\(i)Md")),
                lowercaseMdPresent: source.read("F\(i)md") != nil))
        }

        var buckets: [SensorGroupID: [String]] = [:]
        var unmatched: [CompatibilityReport.UnmatchedKey] = []
        for k in keys.sorted() where k.hasPrefix("T") && k.utf8.count == 4 {
            if let g = SensorGrouping.group(forKey: k) {
                buckets[g, default: []].append(k)
            } else {
                unmatched.append(.init(key: k, type: source.read(k)?.dataType ?? "?"))
            }
        }
        let groups = SensorGroupID.allCases.compactMap { id -> CompatibilityReport.GroupFact? in
            guard let ks = buckets[id], !ks.isEmpty else { return nil }
            return .init(group: id.rawValue, count: ks.count, keys: ks)
        }
        return CompatibilityReport(
            thermaVersion: version, model: env.model, arch: env.arch, macOS: env.macOS,
            thermalState: env.thermalState, totalKeys: keys.count,
            fnum: fact(fnumReading), ftst: fact(source.read("Ftst")),
            fanStatusKeyPresent: source.read("FS! ") != nil,
            fans: fans, sensorGroups: groups, unmatchedTempKeys: unmatched,
            batteryPresent: env.batteryPresent, smartPresent: env.smartPresent)
    }
}
