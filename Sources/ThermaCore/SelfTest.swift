import Foundation

/// Hardware self-test for `thermad --self-test` (owner runs it as root). Forces each fan briefly, verifies the
/// SMC accepted it, and ALWAYS hands the fans back to automatic afterwards. Works against any `SMCWriter`.
public struct SelfTest {
    public struct Check: Equatable, Sendable {
        public enum Status: String, Sendable { case pass = "PASS", fail = "FAIL", info = "INFO" }
        public var status: Status
        public var text: String
    }
    public struct Result: Sendable {
        public var checks: [Check]
        public var header: String
        public var passed: Bool { !checks.contains { $0.status == .fail } }

        /// Plain text suitable for pasting into a GitHub issue.
        public func render() -> String {
            var s = "```\n\(header)\n"
            for c in checks { s += "[\(c.status.rawValue)] \(c.text)\n" }
            s += "RESULT: \(passed ? "PASS" : "FAIL")\n```\n"
            return s
        }
    }

    private let writer: SMCWriter
    private let hold: TimeInterval
    private let sleep: @Sendable (TimeInterval) -> Void
    private let header: String

    public init(
        writer: SMCWriter, header: String = "Therma self-test", hold: TimeInterval = 4,
        sleep: @escaping @Sendable (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    ) {
        self.writer = writer; self.header = header; self.hold = hold; self.sleep = sleep
    }

    private struct FanSnapshot {
        var index: Int
        var md: Double, tg: Double, ac: Double, mn: Double, mx: Double
    }

    public func run() -> Result {
        var checks: [Check] = []
        func add(_ s: Check.Status, _ t: String) { checks.append(.init(status: s, text: t)) }
        let hw = GuardedSMCWriter(writer)

        let report = FanCapabilityProbe.probe(writer)
        for n in report.notes { add(.info, n) }
        guard report.capability == .controllable else {
            add(.fail, "capability: \(report.capability.humanDescription)")
            return Result(checks: checks, header: header)
        }
        add(.pass, "capability: controllable")

        let count = (try? hw.fanCount()) ?? 0
        var snaps: [FanSnapshot] = []
        for i in 0..<count {
            guard let md = try? writer.readNumber("F\(i)Md"), let tg = try? writer.readNumber("F\(i)Tg"),
                let ac = try? writer.readNumber("F\(i)Ac"), let lim = try? hw.limits(fan: i)
            else {
                add(.fail, "fan \(i): cannot snapshot Md/Tg/Ac/Mn/Mx")
                return Result(checks: checks, header: header)
            }
            snaps.append(.init(index: i, md: md, tg: tg, ac: ac, mn: lim.min, mx: lim.max))
            add(.info, "fan \(i): before Md=\(Int(md)) Tg=\(Int(tg)) Ac=\(Int(ac)) range \(Int(lim.min))...\(Int(lim.max))")
        }

        // --- forced phase; no early return below this line, cleanup must always run ---
        var targets: [Int: Double] = [:]
        var forcedAny = false
        for s in snaps {
            let want = min(s.mx, max(s.mn, s.ac + 300))
            do {
                forcedAny = true
                try hw.setMode(fan: s.index, forced: true)
                let applied = try hw.setTarget(fan: s.index, rpm: want)
                targets[s.index] = applied
                add(.pass, "fan \(s.index): wrote Md=1, Tg=\(Int(applied))")
            } catch {
                add(.fail, "fan \(s.index): write failed: \(error)")
            }
        }
        if forcedAny && !targets.isEmpty { sleep(hold) }
        for s in snaps {
            guard let target = targets[s.index] else { continue }
            let md = try? writer.readNumber("F\(s.index)Md")
            add(md == 1 ? .pass : .fail, "fan \(s.index): Md readback \(md.map { String(Int($0)) } ?? "n/a") (expected 1)")
            if let tg = try? writer.readNumber("F\(s.index)Tg") {
                add(abs(tg - target) <= 1 ? .pass : .fail, "fan \(s.index): Tg readback \(Int(tg)) (expected \(Int(target)))")
            }
            if let ac = try? writer.readNumber("F\(s.index)Ac") {
                let delta = target - s.ac
                if abs(delta) < 50 {
                    add(.info, "fan \(s.index): already within 50 rpm of target; movement not measurable (Ac \(Int(s.ac)) → \(Int(ac)))")
                } else {
                    let moved = ac - s.ac
                    let toward = (moved > 0) == (delta > 0) && abs(moved) >= 20
                    add(toward ? .pass : .fail,
                        "fan \(s.index): Ac \(Int(s.ac)) → \(Int(ac)) rpm after \(Int(hold)) s (target \(Int(target)))")
                }
            } else {
                add(.fail, "fan \(s.index): Ac unreadable after forcing")
            }
        }

        // --- cleanup: always ---
        var restoredAll = true
        for s in snaps {
            do { try hw.setMode(fan: s.index, forced: false) } catch {
                restoredAll = false
                add(.fail, "fan \(s.index): restore Md=0 FAILED: \(error)")
            }
        }
        for s in snaps {
            if s.tg > 0, s.tg <= SMCWriteGuard.absoluteMaxRPM {
                try? writer.writeKey("F\(s.index)Tg", bytes: SMCWriteGuard.targetBytes(rpm: s.tg))
            }
            let md = try? writer.readNumber("F\(s.index)Md")
            if md == 0 { add(.pass, "fan \(s.index): restored to auto (Md=0 verified)") } else {
                restoredAll = false
                add(.fail, "fan \(s.index): Md=\(md.map { String(Int($0)) } ?? "n/a") after restore (expected 0)")
            }
        }
        if !restoredAll { add(.fail, "fans may still be forced: restart thermad (it restores auto on start) or reboot the Mac") }
        return Result(checks: checks, header: header)
    }
}
