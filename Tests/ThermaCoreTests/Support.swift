import Foundation

@testable import ThermaCore

/// Manually advanced clock for deterministic watchdog tests.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var t: TimeInterval = 1000
    var now: TimeInterval { lock.lock(); defer { lock.unlock() }; return t }
    func advance(_ d: TimeInterval) { lock.lock(); t += d; lock.unlock() }
    var fn: @Sendable () -> TimeInterval { { [self] in now } }
}

func makeController(
    fans: Int = 2, clock: TestClock = TestClock(), watchdog: TimeInterval = 6
) -> (FanController, InMemorySMCWriter, TestClock) {
    let w = InMemorySMCWriter(fans: fans)
    let c = FanController(writer: w, watchdogTimeout: watchdog, clock: clock.fn)
    return (c, w, clock)
}

let twoFans = [FanLimits(min: 2317, max: 6800), FanLimits(min: 2317, max: 6800)]

/// Peer policy for socket tests: only the user running the tests.
let allowCurrentUser: PeerCheck = PeerPolicy.only([getuid()])
