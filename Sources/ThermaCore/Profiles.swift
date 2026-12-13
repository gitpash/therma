import Foundation

// MARK: - Curves (data)

public struct CurvePoint: Codable, Equatable, Sendable {
    public var temp: Double      // °C
    public var fraction: Double  // 0...1 of the fan's [min, max] range
    public init(_ temp: Double, _ fraction: Double) { self.temp = temp; self.fraction = fraction }
}

/// Piecewise-linear temperature → fan-fraction curve.
/// Below the first point the curve yields `nil` ("let macOS handle it"); above the last point it stays flat.
public struct FanCurve: Codable, Equatable, Sendable {
    public var points: [CurvePoint]
    public init(_ points: [CurvePoint]) { self.points = points.sorted { $0.temp < $1.temp } }

    public func fraction(at temp: Double) -> Double? {
        guard let first = points.first, let last = points.last, temp.isFinite else { return nil }
        if temp < first.temp { return nil }
        if temp >= last.temp { return clamp(last.fraction) }
        for i in 1..<points.count where temp <= points[i].temp {
            let a = points[i - 1], b = points[i]
            let span = b.temp - a.temp
            guard span > 0 else { return clamp(b.fraction) }
            return clamp(a.fraction + (b.fraction - a.fraction) * (temp - a.temp) / span)
        }
        return clamp(last.fraction)
    }

    private func clamp(_ v: Double) -> Double { min(1, max(0, v)) }
}

public enum ProfileID: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto, smart, performance, silent
    public var id: String { rawValue }
    public var title: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
}

public struct FanProfile: Codable, Equatable, Sendable {
    public var id: ProfileID
    /// `nil` curve ⇒ hand control back to Apple.
    public var curve: FanCurve?
    /// Upper cap for the curve output (Silent = 0.20).
    public var maxFraction: Double
    /// At or above this temperature the profile jumps to 100 % (latched, released safetyRelease °C below).
    public var safetyTemp: Double?

    public init(id: ProfileID, curve: FanCurve?, maxFraction: Double = 1, safetyTemp: Double? = nil) {
        self.id = id; self.curve = curve; self.maxFraction = maxFraction; self.safetyTemp = safetyTemp
    }

    public static let autoProfile = FanProfile(id: .auto, curve: nil)
    /// Apple Silicon M2 Pro tuned curve: below 60 °C stays Auto (0 RPM), ~4200 RPM at 78 °C, max by 92 °C.
    public static let smart = FanProfile(
        id: .smart,
        curve: FanCurve([CurvePoint(60, 0.0), CurvePoint(72, 0.25), CurvePoint(82, 0.55), CurvePoint(92, 1.0)]))
    /// Starts 52 °C, proactive cooling without jet noise at 65–72 °C, max by 88 °C.
    public static let performance = FanProfile(
        id: .performance,
        curve: FanCurve([CurvePoint(52, 0.15), CurvePoint(65, 0.40), CurvePoint(78, 0.75), CurvePoint(88, 1.0)]))
    /// Capped at 20 % of range (~3210 RPM on MBP 14"); safety override forces max at ≥ 95 °C.
    public static let silent = FanProfile(
        id: .silent,
        curve: FanCurve([CurvePoint(68, 0.0), CurvePoint(82, 0.20)]),
        maxFraction: 0.20, safetyTemp: 95.0)

    public static let builtins: [ProfileID: FanProfile] = [
        .auto: autoProfile, .smart: smart, .performance: performance, .silent: silent,
    ]
}

public extension SensorSnapshot {
    /// Max of the curated CPU (P/E) and GPU groups (or the generic `.other` fallback on unknown Macs) — the temperature the control loop reacts to.
    var controlTemp: Double? {
        groups.filter { $0.group == .cpuP || $0.group == .cpuE || $0.group == .gpu || $0.group == .other }
            .map(\.maximum).max()
    }
}

// MARK: - Hysteresis engine

public enum FanDecision: Equatable, Sendable {
    case auto
    case fraction(Double)
}

public struct HysteresisConfig: Equatable, Sendable {
    public var downDelta = 3.0        // °C the temp must fall below a step before lowering
    public var minDwell = 10.0        // seconds after any change before lowering again
    public var maxStepUp = 0.25       // max fraction change per evaluation when ramping up
    public var maxStepDown = 0.10     // ... when ramping down
    public var safetyRelease = 4.0    // °C below safetyTemp to release the latch
    public var tempAlpha = 0.35       // EMA smoothing factor (0 < alpha <= 1; >= 1 disables smoothing)
    public init() {}
}

public struct FanPolicyEngine: Sendable {
    public var config: HysteresisConfig
    private var current: Double?       // nil = auto
    private var lastChange: TimeInterval?
    private var latched = false
    private var safetyCooldown = false
    private var lastProfileID: ProfileID?
    private var smoothedTemp: Double?

    public init(config: HysteresisConfig = HysteresisConfig()) { self.config = config }

    public var currentFraction: Double? { current }

    public mutating func reset() {
        current = nil
        lastChange = nil
        latched = false
        safetyCooldown = false
        lastProfileID = nil
        smoothedTemp = nil
    }

    public mutating func evaluate(profile: FanProfile, temp: Double?, now: TimeInterval) -> FanDecision {
        let eps = 1e-9
        guard let temp, temp.isFinite, let curve = profile.curve else { reset(); return .auto }

        if lastProfileID != profile.id {
            safetyCooldown = false
            lastProfileID = profile.id
        }

        // Guard against backward clock jumps so minDwell cannot deadlock.
        if let lc = lastChange, now < lc {
            lastChange = nil
        }

        let smoothed: Double
        if let prev = smoothedTemp, config.tempAlpha < 1 {
            let alpha = max(0, config.tempAlpha)
            smoothed = alpha * temp + (1 - alpha) * prev
        } else {
            smoothed = temp
        }
        smoothedTemp = smoothed

        let safetyCheckTemp = max(temp, smoothed)
        if let s = profile.safetyTemp {
            if safetyCheckTemp >= s {
                latched = true
                safetyCooldown = true
            } else if latched && safetyCheckTemp < s - config.safetyRelease {
                latched = false
            }
        } else {
            latched = false
            safetyCooldown = false
        }
        if latched {
            if current != 1 { current = 1; lastChange = now }
            return .fraction(1)
        }

        let cap = profile.maxFraction
        if let c = current, c > cap + eps, !safetyCooldown {
            current = cap
            lastChange = now
        }
        if let c = current, c <= cap + eps {
            safetyCooldown = false
        }

        let up = curve.fraction(at: smoothed).map { min($0, cap) }
        let down = curve.fraction(at: smoothed + config.downDelta).map { min($0, cap) }
        let dwellOK = lastChange.map { now - $0 >= config.minDwell } ?? true

        if let up, current == nil || up > current! + eps {
            let from = current ?? 0
            current = min(up, from + config.maxStepUp)
            lastChange = now
        } else if let c = current, dwellOK {
            if down == nil {
                if c - config.maxStepDown <= eps { current = nil; lastChange = now }
                else { current = c - config.maxStepDown; lastChange = now }
            } else if let d = down, d < c - eps {
                current = max(d, c - config.maxStepDown)
                lastChange = now
            }
        }
        return current.map { .fraction($0) } ?? .auto
    }
}

// MARK: - Manual override

public struct ManualOverride: Codable, Equatable, Sendable {
    public var fraction: Double
    public var isMaxNow: Bool
    public var expiresAt: TimeInterval?   // MonotonicClock seconds (see `percent`/`maxNow`); nil = until cancelled

    public init(fraction: Double, isMaxNow: Bool = false, expiresAt: TimeInterval? = nil) {
        self.fraction = min(1, max(0, fraction)); self.isMaxNow = isMaxNow; self.expiresAt = expiresAt
    }
    public static func percent(_ p: Double, duration: TimeInterval? = nil, now: TimeInterval) -> ManualOverride {
        ManualOverride(fraction: p / 100, expiresAt: duration.map { now + $0 })
    }
    public static func maxNow(duration: TimeInterval? = nil, now: TimeInterval) -> ManualOverride {
        ManualOverride(fraction: 1, isMaxNow: true, expiresAt: duration.map { now + $0 })
    }
    public func isActive(at now: TimeInterval) -> Bool { expiresAt.map { now < $0 } ?? true }
}

// MARK: - Settings / control state

public struct ThermaSettings: Codable, Equatable, Sendable {
    public var profile: ProfileID = .auto
    public var triggerBundleIDs: [String] = []
    public init() {}
}

public enum ModeSource: Equatable, Sendable { case manual, trigger, override }

public enum EffectiveMode: Equatable, Sendable {
    case profile(ProfileID, ModeSource)
    case override(ManualOverride)
}

public struct ControlState: Sendable {
    public var settings: ThermaSettings
    public private(set) var override: ManualOverride?
    public private(set) var triggerActive = false
    /// User chose a profile while a trigger was active: manual wins until the trigger apps all quit.
    public private(set) var triggerSuppressed = false

    public init(settings: ThermaSettings = ThermaSettings()) { self.settings = settings }

    public mutating func selectProfile(_ id: ProfileID) {
        settings.profile = id
        override = nil
        if triggerActive { triggerSuppressed = true }
    }
    public mutating func setOverride(_ o: ManualOverride?) { override = o }
    public mutating func updateRunning(_ running: Set<String>) {
        triggerActive = !Set(settings.triggerBundleIDs).isDisjoint(with: running)
        if !triggerActive { triggerSuppressed = false }
    }
    public mutating func expireOverride(now: TimeInterval) {
        if let o = override, !o.isActive(at: now) { override = nil }
    }
    public func effective(now: TimeInterval) -> EffectiveMode {
        if let o = override, o.isActive(at: now) { return .override(o) }
        if triggerActive && !triggerSuppressed { return .profile(.performance, .trigger) }
        return .profile(settings.profile, .manual)
    }
}

// MARK: - Brain

public struct FanLimits: Equatable, Sendable {
    public var min: Double
    public var max: Double
    public init(min: Double, max: Double) { self.min = min; self.max = max }
}

public enum HelperCommand: Equatable, Sendable {
    case auto
    case set([Double])
}

public struct ControlInput: Sendable {
    public var now: TimeInterval
    public var controlTemp: Double?
    public var fans: [FanLimits]
    public var runningBundleIDs: Set<String>
    public var helperReachable: Bool
    public init(now: TimeInterval, controlTemp: Double?, fans: [FanLimits], runningBundleIDs: Set<String> = [], helperReachable: Bool) {
        self.now = now; self.controlTemp = controlTemp; self.fans = fans
        self.runningBundleIDs = runningBundleIDs; self.helperReachable = helperReachable
    }
}

public struct ControlOutput: Equatable, Sendable {
    public var mode: EffectiveMode
    /// nil ⇒ do nothing (helper unreachable).
    public var command: HelperCommand?
    public var note: String?
}

public struct ThermaBrain: Sendable {
    public var state: ControlState
    public var engine: FanPolicyEngine
    public var profiles: [ProfileID: FanProfile]
    public static let overrideSafetyTemp = 95.0

    public init(
        settings: ThermaSettings = ThermaSettings(), config: HysteresisConfig = HysteresisConfig(),
        profiles: [ProfileID: FanProfile] = FanProfile.builtins
    ) {
        state = ControlState(settings: settings)
        engine = FanPolicyEngine(config: config)
        self.profiles = profiles
    }

    public static func rpms(fraction: Double, fans: [FanLimits]) -> [Double] {
        let f = min(1, max(0, fraction))
        return fans.map { ($0.min + f * ($0.max - $0.min)).rounded() }
    }

    public mutating func step(_ input: ControlInput) -> ControlOutput {
        state.updateRunning(input.runningBundleIDs)
        state.expireOverride(now: input.now)
        let mode = state.effective(now: input.now)

        guard input.helperReachable else {
            engine.reset()
            return ControlOutput(mode: mode, command: nil, note: "helper unreachable — doing nothing")
        }
        guard !input.fans.isEmpty else {
            return ControlOutput(mode: mode, command: .auto, note: "no fans")
        }
        guard input.fans.allSatisfy({ $0.min.isFinite && $0.max.isFinite && $0.min > 0 && $0.max >= $0.min }) else {
            engine.reset()
            return ControlOutput(mode: mode, command: .auto, note: "invalid fan limits — auto")
        }

        switch mode {
        case .override(let o):
            engine.reset()
            let hot = (input.controlTemp ?? 0) >= Self.overrideSafetyTemp
            if input.controlTemp == nil && !o.isMaxNow {
                return ControlOutput(mode: mode, command: .auto, note: "sensors unreadable — auto")
            }
            let f = (o.isMaxNow || hot) ? 1 : o.fraction
            return ControlOutput(mode: mode, command: .set(Self.rpms(fraction: f, fans: input.fans)), note: hot && !o.isMaxNow ? "safety: max" : nil)

        case .profile(let id, _):
            let profile = profiles[id] ?? .autoProfile
            if profile.curve != nil && input.controlTemp == nil {
                engine.reset()
                return ControlOutput(mode: mode, command: .auto, note: "sensors unreadable — auto")
            }
            switch engine.evaluate(profile: profile, temp: input.controlTemp, now: input.now) {
            case .auto:
                return ControlOutput(mode: mode, command: .auto, note: nil)
            case .fraction(let f):
                return ControlOutput(mode: mode, command: .set(Self.rpms(fraction: f, fans: input.fans)), note: nil)
            }
        }
    }
}

// MARK: - Persistence

public struct SettingsStore: Sendable {
    public let url: URL
    public init(url: URL = SettingsStore.defaultURL) { self.url = url }

    public static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Therma/settings.json")
    }

    public func load() -> ThermaSettings {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return ThermaSettings()
        }
        guard let d = try? Data(contentsOf: url) else {
            return ThermaSettings()
        }
        if let s = try? JSONDecoder().decode(ThermaSettings.self, from: d) {
            return s
        }
        let backupURL = url.appendingPathExtension("corrupt")
        if !FileManager.default.fileExists(atPath: backupURL.path) {
            try? FileManager.default.copyItem(at: url, to: backupURL)
        }
        return ThermaSettings()
    }

    public func save(_ s: ThermaSettings) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? enc.encode(s) { try? d.write(to: url, options: .atomic) }
    }
}
