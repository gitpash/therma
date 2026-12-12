import Foundation
import Testing

@testable import ThermaCore

@Suite struct WhitelistTests {
    @Test func allowsOnlyModeAndTarget() {
        #expect(SMCWriteGuard.isAllowed("F0Md"))
        #expect(SMCWriteGuard.isAllowed("F1Tg"))
        #expect(SMCWriteGuard.isAllowed("F7Md"))
        for bad in ["F0Ac", "F0Mn", "F0Mx", "FNum", "Ftst", "F8Md", "F10M", "f0Md", "F0md", "TC0P", "", "F0MdX", "#KEY", "FS! "] {
            #expect(!SMCWriteGuard.isAllowed(bad), "\(bad)")
        }
    }

    @Test func validatesPayloads() throws {
        try SMCWriteGuard.validate(key: "F0Md", bytes: [0])
        try SMCWriteGuard.validate(key: "F0Md", bytes: [1])
        #expect(throws: SMCWriteError.self) { try SMCWriteGuard.validate(key: "F0Md", bytes: [2]) }
        #expect(throws: SMCWriteError.self) { try SMCWriteGuard.validate(key: "F0Md", bytes: [0, 0]) }
        try SMCWriteGuard.validate(key: "F0Tg", bytes: SMCWriteGuard.targetBytes(rpm: 4000))
        #expect(throws: SMCWriteError.self) { try SMCWriteGuard.validate(key: "F0Tg", bytes: [0, 0]) }
        #expect(throws: SMCWriteError.self) {
            try SMCWriteGuard.validate(key: "F0Tg", bytes: SMCWriteGuard.targetBytes(rpm: 50_000))
        }
        #expect(throws: SMCWriteError.self) {
            try SMCWriteGuard.validate(key: "F0Tg", bytes: SMCWriteGuard.targetBytes(rpm: -1))
        }
        #expect(throws: SMCWriteError.self) {
            try SMCWriteGuard.validate(key: "F0Tg", bytes: SMCWriteGuard.targetBytes(rpm: .nan))
        }
        #expect(throws: SMCWriteError.self) { try SMCWriteGuard.validate(key: "F0Ac", bytes: [0, 0, 0, 0]) }
    }

    @Test func floatEncodingRoundTrips() {
        let b = SMCWriteGuard.targetBytes(rpm: 4396.5)
        #expect(b.count == 4)
        #expect(SMCWriteGuard.decodeTarget(b) == 4396.5)
    }

    @Test func fakeWriterRefusesNonWhitelistedKeys() {
        let w = InMemorySMCWriter()
        #expect(throws: SMCWriteError.self) { try w.writeKey("F0Mx", bytes: SMCWriteGuard.targetBytes(rpm: 9000)) }
        #expect(w.writes.isEmpty)
    }

    @Test func guardedWriterClampsToSMCLimits() throws {
        let w = InMemorySMCWriter()
        let g = GuardedSMCWriter(w)
        #expect(try g.setTarget(fan: 0, rpm: 100) == 2317)
        #expect(try g.setTarget(fan: 0, rpm: 99_999) == 6800)
        #expect(try g.setTarget(fan: 1, rpm: 4000) == 4000)
        #expect(throws: SMCWriteError.self) { try g.setTarget(fan: 0, rpm: .nan) }
        #expect(throws: SMCWriteError.self) { try g.setTarget(fan: 9, rpm: 4000) }
        #expect(w.writes.allSatisfy { SMCWriteGuard.isAllowed($0.key) })
    }
}

@Suite struct ControllerTests {
    @Test func setForcesModeAndClampsEveryFan() {
        let (c, w, _) = makeController()
        let r = c.handle(.set([100, 9999]))
        #expect(r.ok)
        #expect(r.applied == [2317, 6800])
        #expect(c.isForced)
        #expect(w.value("F0Md") == 1 && w.value("F1Md") == 1)
        #expect(w.value("F0Tg") == 2317 && w.value("F1Tg") == 6800)
        #expect(w.writes.allSatisfy { ["F0Md", "F1Md", "F0Tg", "F1Tg"].contains($0.key) })
    }

    @Test func singleValueBroadcastsAndWrongCountRejected() {
        let (c, w, _) = makeController()
        #expect(c.handle(.set([4000])).applied == [4000, 4000])
        w.clearWrites()
        let bad = c.handle(.set([1, 2, 3]))
        #expect(!bad.ok)
        #expect(w.writes.isEmpty)
    }

    @Test func autoWritesModeZeroOnlyWhenForced() {
        let (c, w, _) = makeController()
        #expect(c.handle(.auto).ok)
        #expect(w.writes.isEmpty, "auto while not forced must not touch hardware (don't fight other tools)")
        _ = c.handle(.set([4000]))
        w.clearWrites()
        #expect(c.handle(.auto).ok)
        #expect(!c.isForced)
        #expect(w.value("F0Md") == 0 && w.value("F1Md") == 0)
    }

    @Test func watchdogRestoresAutoAfterSilence() {
        let (c, w, clock) = makeController()
        _ = c.handle(.set([4000]))
        clock.advance(5.9); c.tick()
        #expect(c.isForced)
        clock.advance(0.2); c.tick()
        #expect(!c.isForced)
        #expect(w.value("F0Md") == 0 && w.value("F1Md") == 0)
    }

    @Test func anyMessageIsAHeartbeat() {
        let (c, _, clock) = makeController()
        _ = c.handle(.set([4000]))
        for _ in 0..<5 {
            clock.advance(4); _ = c.handle(.ping); c.tick()
        }
        #expect(c.isForced)
        clock.advance(6); c.tick()
        #expect(!c.isForced)
    }

    @Test func watchdogIdleWhenNotForced() {
        let (c, w, clock) = makeController()
        clock.advance(100); c.tick()
        #expect(w.writes.isEmpty)
    }

    @Test func lastDisconnectRestoresAuto() {
        let (c, w, _) = makeController()
        c.connectionOpened(); c.connectionOpened()
        _ = c.handle(.set([4000]))
        c.connectionClosed()
        #expect(c.isForced)
        c.connectionClosed()
        #expect(!c.isForced)
        #expect(w.value("F0Md") == 0)
    }

    @Test func shutdownRestoresAuto() {
        let (c, w, _) = makeController()
        _ = c.handle(.set([4000]))
        c.shutdown()
        #expect(!c.isForced)
        #expect(w.value("F1Md") == 0)
    }

    @Test func startupForcesAutoUnconditionally() {
        let (c, w, _) = makeController()
        w.setValue("F0Md", 1)
        #expect(c.forceAutoUnconditionally())
        #expect(w.value("F0Md") == 0)
        #expect(w.writes.map(\.key) == ["F0Md", "F1Md"])
    }

    @Test func hardwareFailureWhileSettingTriggersRestoreAttempt() {
        let (c, w, clock) = makeController()
        _ = c.handle(.set([4000]))
        w.setFailing(true)
        let r = c.handle(.set([5000]))
        #expect(!r.ok)
        #expect(c.isForced, "could not restore, must stay flagged so the watchdog retries")
        w.setFailing(false)
        clock.advance(7); c.tick()
        #expect(!c.isForced)
        #expect(w.value("F0Md") == 0)
    }

    @Test func statusReportsFans() {
        let (c, _, _) = makeController()
        let r = c.handle(.status)
        #expect(r.ok)
        #expect(r.fans?.count == 2)
        #expect(r.fans?.first?.maxRPM == 6800)
        #expect(r.forced == false)
    }
}
