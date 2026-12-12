import Foundation
import Testing

@testable import ThermaCore

@Suite struct CurveTests {
    @Test func piecewiseLinear() {
        let c = FanCurve([CurvePoint(55, 0), CurvePoint(85, 1)])
        #expect(c.fraction(at: 54.9) == nil)
        #expect(c.fraction(at: 55) == 0)
        #expect(abs(c.fraction(at: 70)! - 0.5) < 1e-9)
        #expect(c.fraction(at: 85) == 1)
        #expect(c.fraction(at: 110) == 1)
        #expect(c.fraction(at: .nan) == nil)
    }

    @Test func pointsAreSortedAndMultiSegment() {
        let c = FanCurve([CurvePoint(60, 0.5), CurvePoint(40, 0), CurvePoint(80, 1)])
        #expect(c.points.first?.temp == 40)
        #expect(abs(c.fraction(at: 50)! - 0.25) < 1e-9)
        #expect(abs(c.fraction(at: 70)! - 0.75) < 1e-9)
    }

    @Test func builtinProfilesMatchSpec() {
        #expect(FanProfile.smart.curve?.points.first?.temp == 60)
        #expect(FanProfile.smart.curve?.fraction(at: 72) == 0.25)
        #expect(FanProfile.smart.curve?.fraction(at: 82) == 0.55)
        #expect(FanProfile.smart.curve?.fraction(at: 92) == 1)
        #expect(FanProfile.performance.curve?.points.first?.temp == 52)
        #expect(FanProfile.performance.curve?.fraction(at: 88) == 1)
        #expect(FanProfile.performance.curve!.fraction(at: 65)! > FanProfile.smart.curve!.fraction(at: 65) ?? 0)
        #expect(FanProfile.silent.curve?.points.first?.temp == 68)
        #expect(FanProfile.silent.maxFraction == 0.20)
        #expect(FanProfile.silent.safetyTemp == 95)
        #expect(ThermaBrain.overrideSafetyTemp == 95)
        #expect(FanProfile.autoProfile.curve == nil)
    }

    @Test func curvesAreCodable() throws {
        let d = try JSONEncoder().encode(FanProfile.silent)
        #expect(try JSONDecoder().decode(FanProfile.self, from: d) == FanProfile.silent)
    }

    @Test func controlTempIsMaxOfCPUAndGPU() {
        let snap = SensorSnapshot(
            date: Date(),
            groups: [
                SensorGroup(group: .cpuP, average: 60, maximum: 70, count: 3),
                SensorGroup(group: .gpu, average: 50, maximum: 75, count: 3),
                SensorGroup(group: .ssd, average: 90, maximum: 90, count: 1),
                SensorGroup(group: .battery, average: 99, maximum: 99, count: 1),
            ], fans: [], thermalState: "nominal", battery: nil, smart: nil, error: nil)
        #expect(snap.controlTemp == 75)
        #expect(SensorSnapshot.empty.controlTemp == nil)
    }
}

@Suite struct EngineTests {
    func fraction(_ d: FanDecision) -> Double? { if case .fraction(let f) = d { return f }; return nil }

    @Test func autoProfileAndNoSensorsGiveAuto() {
        var e = FanPolicyEngine()
        #expect(e.evaluate(profile: .autoProfile, temp: 90, now: 0) == .auto)
        #expect(e.evaluate(profile: .smart, temp: nil, now: 1) == .auto)
        #expect(e.evaluate(profile: .smart, temp: .nan, now: 2) == .auto)
    }

    @Test func belowStartStaysAuto() {
        var e = FanPolicyEngine()
        #expect(e.evaluate(profile: .smart, temp: 50, now: 0) == .auto)
    }

    @Test func rampsUpWithRateLimit() {
        var e = FanPolicyEngine()
        let d1 = e.evaluate(profile: .performance, temp: 90, now: 0)   // target 1.0
        #expect(fraction(d1) == 0.25)
        #expect(fraction(e.evaluate(profile: .performance, temp: 90, now: 2)) == 0.5)
        #expect(fraction(e.evaluate(profile: .performance, temp: 90, now: 4)) == 0.75)
        #expect(fraction(e.evaluate(profile: .performance, temp: 90, now: 6)) == 1.0)
        #expect(fraction(e.evaluate(profile: .performance, temp: 90, now: 8)) == 1.0)
    }

    @Test func hysteresisAndDwellPreventHunting() {
        var e = FanPolicyEngine()
        var now = 0.0
        for _ in 0..<5 { _ = e.evaluate(profile: .smart, temp: 92, now: now); now += 2 }  // reach 1.0
        #expect(e.currentFraction == 1)
        // temp drops 1°C: within hysteresis → hold.
        #expect(fraction(e.evaluate(profile: .smart, temp: 91, now: now + 20)) == 1)
        // Temp falls well below, but dwell has not elapsed since the last change.
        var e2 = FanPolicyEngine()
        for i in 0..<5 { _ = e2.evaluate(profile: .smart, temp: 92, now: Double(i) * 2) }  // last change at t=6 (reached 1.0)
        #expect(fraction(e2.evaluate(profile: .smart, temp: 60, now: 9)) == 1, "dwell 10s not elapsed")
        let after = fraction(e2.evaluate(profile: .smart, temp: 60, now: 17))
        #expect(after == 0.9, "down step limited to 0.10")
    }

    @Test func noOscillationOnNoisyTemperature() {
        var e = FanPolicyEngine()
        var changes = 0
        var prev: Double?
        var t = 0.0
        for i in 0..<60 {
            let temp = 70 + (i % 2 == 0 ? 1.0 : -1.0)  // ±1°C jitter
            if case .fraction(let f) = e.evaluate(profile: .smart, temp: temp, now: t) {
                if let p = prev, f != p { changes += 1 }
                prev = f
            }
            t += 2
        }
        // Ramp-up to the +1°C plateau only; no sawtooth afterwards.
        #expect(changes <= 3, "changes: \(changes)")
    }

    @Test func returnsToAutoSmoothly() {
        var e = FanPolicyEngine()
        for i in 0..<4 { _ = e.evaluate(profile: .smart, temp: 64, now: Double(i) * 2) }
        #expect(e.currentFraction != nil)
        var t = 100.0
        var d: FanDecision = .fraction(1)
        for _ in 0..<20 { d = e.evaluate(profile: .smart, temp: 40, now: t); t += 11 }
        #expect(d == .auto)
    }

    @Test func silentIsCapped() {
        var e = FanPolicyEngine()
        var t = 0.0
        var last: Double = 0
        for _ in 0..<10 { last = fraction(e.evaluate(profile: .silent, temp: 85, now: t)) ?? -1; t += 2 }
        #expect(abs(last - 0.20) < 1e-9)
    }

    @Test func silentSafetyOverrideForcesMaxAndIsLatched() {
        var e = FanPolicyEngine()
        #expect(fraction(e.evaluate(profile: .silent, temp: 70, now: 0)) != 1)
        #expect(fraction(e.evaluate(profile: .silent, temp: 95, now: 2)) == 1, "immediate, no rate limit")
        #expect(fraction(e.evaluate(profile: .silent, temp: 92, now: 4)) == 1, "latched until < 91")
        #expect(fraction(e.evaluate(profile: .silent, temp: 90, now: 6)) == 1, "dwell")
        #expect((fraction(e.evaluate(profile: .silent, temp: 90, now: 30)) ?? 1) < 1, "released and ramps down")
    }

    @Test func emaDampensBriefSpikeWhileSafetyTriggersImmediately() {
        // Brief spike 58 -> 78 -> 58 on Smart: EMA (alpha=0.35) gives smoothed=65°C (~0.104),
        // well below raw 78°C target (~0.43, or 0.25 with rate limit).
        var e = FanPolicyEngine()
        #expect(e.evaluate(profile: .smart, temp: 58, now: 0) == .auto)
        let spike = fraction(e.evaluate(profile: .smart, temp: 78, now: 2))!
        let unsmoothedAt78 = FanProfile.smart.curve!.fraction(at: 78)!
        #expect(spike < 0.15 && spike < unsmoothedAt78, "EMA should dampen single brief spike (got \(spike))")
        let afterSpike = fraction(e.evaluate(profile: .smart, temp: 58, now: 4))!
        #expect(afterSpike <= spike, "cooling back to 58 should not ramp up further")

        // Emergency spike >= 95°C on Silent must trigger safetyTemp immediately without EMA delay.
        var silentEngine = FanPolicyEngine()
        #expect(silentEngine.evaluate(profile: .silent, temp: 58, now: 0) == .auto)
        // Smoothed temp is only 0.35*95 + 0.65*58 = 70.95°C, yet raw temp >= 95 must latch immediately.
        #expect(fraction(silentEngine.evaluate(profile: .silent, temp: 95, now: 2)) == 1)
    }
}

@Suite struct OverrideAndTriggerTests {
    @Test func overrideExpires() {
        let o = ManualOverride.percent(50, duration: 1800, now: 1000)
        #expect(o.isActive(at: 2799))
        #expect(!o.isActive(at: 2800))
        #expect(ManualOverride.maxNow(now: 0).isActive(at: 1e12))
        #expect(ManualOverride(fraction: 5).fraction == 1)
    }

    @Test func overrideTimerRevertsToProfileInBrain() {
        var brain = ThermaBrain(settings: ThermaSettings())
        brain.state.setOverride(.percent(50, duration: 60, now: 0))
        func inp(_ t: Double) -> ControlInput { ControlInput(now: t, controlTemp: 50, fans: twoFans, helperReachable: true) }
        let a = brain.step(inp(10))
        #expect(a.command == .set([4559, 4559]))
        let b = brain.step(inp(61))
        #expect(b.mode == .profile(.auto, .manual))
        #expect(b.command == .auto)
        #expect(brain.state.override == nil)
    }

    @Test func maxNowSetsMaxRPM() {
        var brain = ThermaBrain()
        brain.state.setOverride(.maxNow(now: 0))
        let o = brain.step(ControlInput(now: 1, controlTemp: nil, fans: twoFans, helperReachable: true))
        #expect(o.command == .set([6800, 6800]))
    }

    @Test func fixedOverrideWithoutSensorsAsksForAuto() {
        var brain = ThermaBrain()
        brain.state.setOverride(.percent(10, now: 0))
        let o = brain.step(ControlInput(now: 1, controlTemp: nil, fans: twoFans, helperReachable: true))
        #expect(o.command == .auto)
    }

    @Test func fixedOverrideHasSafetyCeiling() {
        var brain = ThermaBrain()
        brain.state.setOverride(.percent(10, now: 0))
        let below = brain.step(ControlInput(now: 1, controlTemp: 94, fans: twoFans, helperReachable: true))
        #expect(below.command != .set([6800, 6800]))
        let o = brain.step(ControlInput(now: 2, controlTemp: 95, fans: twoFans, helperReachable: true))
        #expect(o.command == .set([6800, 6800]))
    }

    @Test func triggerSwitchesToPerformanceAndReverts() {
        var s = ThermaSettings()
        s.profile = .smart
        s.triggerBundleIDs = ["com.apple.dt.Xcode"]
        var brain = ThermaBrain(settings: s)
        let off = brain.step(ControlInput(now: 0, controlTemp: 55, fans: twoFans, runningBundleIDs: ["com.apple.finder"], helperReachable: true))
        #expect(off.mode == .profile(.smart, .manual))
        let on = brain.step(ControlInput(now: 2, controlTemp: 55, fans: twoFans, runningBundleIDs: ["com.apple.dt.Xcode"], helperReachable: true))
        #expect(on.mode == .profile(.performance, .trigger))
        #expect(on.command != .auto)
        let closed = brain.step(ControlInput(now: 4, controlTemp: 55, fans: twoFans, runningBundleIDs: [], helperReachable: true))
        #expect(closed.mode == .profile(.smart, .manual))
    }

    @Test func manualChoiceBeatsTriggerUntilAppQuits() {
        var s = ThermaSettings()
        s.triggerBundleIDs = ["x.game"]
        var brain = ThermaBrain(settings: s)
        _ = brain.step(ControlInput(now: 0, controlTemp: 50, fans: twoFans, runningBundleIDs: ["x.game"], helperReachable: true))
        #expect(brain.state.effective(now: 0) == .profile(.performance, .trigger))
        brain.state.selectProfile(.silent)
        #expect(brain.state.effective(now: 1) == .profile(.silent, .manual))
        _ = brain.step(ControlInput(now: 2, controlTemp: 50, fans: twoFans, runningBundleIDs: ["x.game"], helperReachable: true))
        #expect(brain.state.effective(now: 2) == .profile(.silent, .manual))
        _ = brain.step(ControlInput(now: 3, controlTemp: 50, fans: twoFans, runningBundleIDs: [], helperReachable: true))
        _ = brain.step(ControlInput(now: 4, controlTemp: 50, fans: twoFans, runningBundleIDs: ["x.game"], helperReachable: true))
        #expect(brain.state.effective(now: 4) == .profile(.performance, .trigger), "new launch triggers again")
    }

    @Test func overrideBeatsTrigger() {
        var s = ThermaSettings(); s.triggerBundleIDs = ["x.game"]
        var brain = ThermaBrain(settings: s)
        brain.state.setOverride(.percent(20, now: 0))
        let o = brain.step(ControlInput(now: 1, controlTemp: 50, fans: twoFans, runningBundleIDs: ["x.game"], helperReachable: true))
        if case .override = o.mode {} else { Issue.record("expected override mode") }
    }

    @Test func helperUnreachableDoesNothing() {
        var s = ThermaSettings(); s.profile = .performance
        var brain = ThermaBrain(settings: s)
        let o = brain.step(ControlInput(now: 0, controlTemp: 80, fans: twoFans, helperReachable: false))
        #expect(o.command == nil)
    }

    @Test func sensorsUnreadableAsksForAuto() {
        var s = ThermaSettings(); s.profile = .performance
        var brain = ThermaBrain(settings: s)
        _ = brain.step(ControlInput(now: 0, controlTemp: 80, fans: twoFans, helperReachable: true))
        let o = brain.step(ControlInput(now: 2, controlTemp: nil, fans: twoFans, helperReachable: true))
        #expect(o.command == .auto)
    }

    @Test func profileOutputIsInFanRange() {
        var s = ThermaSettings(); s.profile = .performance
        var brain = ThermaBrain(settings: s)
        var t = 0.0
        for _ in 0..<10 {
            let o = brain.step(ControlInput(now: t, controlTemp: 90, fans: twoFans, helperReachable: true))
            if case .set(let r) = o.command { #expect(r.allSatisfy { $0 >= 2317 && $0 <= 6800 }) }
            t += 2
        }
    }
}

@Suite struct SettingsStoreTests {
    @Test func roundTripAndMissingFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("therma-\(UUID().uuidString)")
        let store = SettingsStore(url: dir.appendingPathComponent("sub/settings.json"))
        #expect(store.load() == ThermaSettings())
        var s = ThermaSettings()
        s.profile = .silent
        s.triggerBundleIDs = ["a.b", "c.d"]
        store.save(s)
        #expect(store.load() == s)
        try? FileManager.default.removeItem(at: dir)
    }
}
