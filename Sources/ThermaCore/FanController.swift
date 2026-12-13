import Foundation

// MARK: - Wire protocol (line-delimited JSON)

public struct HelperRequest: Codable, Equatable, Sendable {
    public var cmd: String
    public var rpm: [Double]?
    public init(cmd: String, rpm: [Double]? = nil) { self.cmd = cmd; self.rpm = rpm }

    public static func set(_ rpm: [Double]) -> HelperRequest { .init(cmd: "set", rpm: rpm) }
    public static let auto = HelperRequest(cmd: "auto")
    public static let ping = HelperRequest(cmd: "ping")
    public static let status = HelperRequest(cmd: "status")
}

public struct HelperFanInfo: Codable, Equatable, Sendable {
    public var index: Int
    public var minRPM: Double?
    public var maxRPM: Double?
    public var targetRPM: Double?
    public var mode: Int?
}

public struct HelperResponse: Codable, Equatable, Sendable {
    public var ok: Bool
    public var error: String?
    public var forced: Bool?
    public var applied: [Double]?
    public var fans: [HelperFanInfo]?
    public var version: Int?
    /// Fan capability: "controllable" | "fanless" | "unsupported" (ping/status/set responses).
    public var capability: String?
    public var capabilityReason: String?
    /// Informational probe facts (e.g. Ftst presence).
    public var notes: [String]?
    /// Helper build version string (`ThermaVersion.current`).
    public var build: String?

    public var fanCapability: FanCapability? {
        capability.flatMap { FanCapability(wireName: $0, reason: capabilityReason) }
    }

    public static func success(forced: Bool? = nil, applied: [Double]? = nil, fans: [HelperFanInfo]? = nil) -> HelperResponse {
        HelperResponse(ok: true, error: nil, forced: forced, applied: applied, fans: fans, version: HelperProtocol.version)
    }
    public static func failure(_ message: String, forced: Bool? = nil) -> HelperResponse {
        HelperResponse(ok: false, error: message, forced: forced, applied: nil, fans: nil, version: HelperProtocol.version)
    }
}

public enum HelperProtocolError: Error, Equatable, CustomStringConvertible, Sendable {
    case empty
    case tooLong
    case malformed
    case unknownCommand(String)
    case badRPM(String)

    public var description: String {
        switch self {
        case .empty: return "empty line"
        case .tooLong: return "line too long"
        case .malformed: return "malformed JSON request"
        case .unknownCommand(let c): return "unknown command '\(c.prefix(32))'"
        case .badRPM(let r): return "bad rpm: \(r)"
        }
    }
}

public enum HelperProtocol {
    public static let version = 1
    public static let maxLineBytes = 4096
    public static let maxFans = 8
    public static let defaultSocketPath = "/var/run/therma.sock"
    public static let commands: Set<String> = ["set", "auto", "ping", "status"]

    /// Parses and validates one request line (without trailing newline).
    public static func parse(line: Data) -> Result<HelperRequest, HelperProtocolError> {
        guard line.count <= maxLineBytes else { return .failure(.tooLong) }
        let trimmed = line.filter { $0 != 0x0D }
        guard !trimmed.isEmpty else { return .failure(.empty) }
        guard let req = try? JSONDecoder().decode(HelperRequest.self, from: trimmed) else {
            return .failure(.malformed)
        }
        guard commands.contains(req.cmd) else { return .failure(.unknownCommand(req.cmd)) }
        if req.cmd == "set" {
            guard let rpm = req.rpm, !rpm.isEmpty else { return .failure(.badRPM("missing")) }
            guard rpm.count <= maxFans else { return .failure(.badRPM("too many entries")) }
            guard rpm.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= SMCWriteGuard.absoluteMaxRPM }) else {
                return .failure(.badRPM("out of range"))
            }
        } else if req.rpm != nil {
            return .failure(.badRPM("unexpected for \(req.cmd)"))
        }
        return .success(req)
    }

    public static func encode(_ response: HelperResponse) -> Data {
        var d = (try? JSONEncoder().encode(response)) ?? Data("{\"ok\":false}".utf8)
        d.append(0x0A)
        return d
    }

    public static func encode(_ request: HelperRequest) -> Data {
        var d = (try? JSONEncoder().encode(request)) ?? Data()
        d.append(0x0A)
        return d
    }
}

// MARK: - Monotonic clock

public enum MonotonicClock {
    /// Monotonic time in seconds that advances across macOS sleep (unlike `ProcessInfo.systemUptime`).
    public static func now() -> TimeInterval {
        TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000.0
    }
}

// MARK: - Controller (state machine + watchdog)

/// Owns the fan-forcing state. All hardware access goes through `GuardedSMCWriter`.
/// Thread-safe; time comes from an injectable monotonic clock (seconds).
public final class FanController: @unchecked Sendable {
    private let hw: GuardedSMCWriter
    private let clock: @Sendable () -> TimeInterval
    public let watchdogTimeout: TimeInterval
    private let log: @Sendable (String) -> Void
    private let tickFailureLogInterval: TimeInterval = 30

    private let lock = NSLock()
    private var forced = false
    private var shuttingDown = false
    private var lastMessage: TimeInterval
    private var lastTickFailureLog: TimeInterval?
    private var connections = 0
    private var capabilityReport: FanCapabilityReport
    private var lastProbe: TimeInterval
    private let reprobeInterval: TimeInterval = 30

    public init(
        writer: SMCWriter,
        watchdogTimeout: TimeInterval = 6,
        clock: @escaping @Sendable () -> TimeInterval = MonotonicClock.now,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.hw = GuardedSMCWriter(writer)
        self.watchdogTimeout = watchdogTimeout
        self.clock = clock
        self.log = log
        self.lastMessage = clock()
        self.capabilityReport = FanCapabilityProbe.probe(writer)
        self.lastProbe = clock()
        if capabilityReport.capability != .controllable {
            log("capability: \(capabilityReport.capability.humanDescription)")
        }
        for n in capabilityReport.notes { log("note: \(n)") }
    }

    public var capability: FanCapability { lock.lock(); defer { lock.unlock() }; return capabilityReport.capability }
    public var capabilityNotes: [String] { lock.lock(); defer { lock.unlock() }; return capabilityReport.notes }

    public var isForced: Bool { lock.lock(); defer { lock.unlock() }; return forced }

    // MARK: Requests

    public func handle(_ request: HelperRequest) -> HelperResponse {
        lock.lock(); defer { lock.unlock() }
        lastMessage = clock()  // any valid message is a heartbeat
        if capabilityReport.capability != .controllable, clock() - lastProbe >= reprobeInterval {
            capabilityReport = FanCapabilityProbe.probe(hw.inner)
            lastProbe = clock()
        }
        var r = handleLocked(request)
        r.capability = capabilityReport.capability.wireName
        r.capabilityReason = capabilityReport.capability.reason
        r.notes = capabilityReport.notes.isEmpty ? nil : capabilityReport.notes
        r.build = ThermaVersion.current
        return r
    }

    private func handleLocked(_ request: HelperRequest) -> HelperResponse {
        switch request.cmd {
        case "ping":
            return .success(forced: forced)
        case "status":
            return .success(forced: forced, fans: readFans())
        case "auto":
            if !forced { return .success(forced: false) }
            return restoreAutoLocked() ? .success(forced: false) : .failure("failed to restore auto", forced: forced)
        case "set":
            return setLocked(request.rpm ?? [])
        default:
            return .failure("unknown command")
        }
    }

    private func setLocked(_ rpm: [Double]) -> HelperResponse {
        if shuttingDown {
            return .failure("daemon is shutting down", forced: forced)
        }
        switch capabilityReport.capability {
        case .controllable: break
        case .fanless:
            return .failure("no controllable fans on this Mac (fanless)", forced: forced)
        case .unsupported(let reason):
            return .failure("fan control unsupported: \(reason)", forced: forced)
        }
        let count: Int
        do { count = try hw.fanCount() } catch { return .failure("\(error)", forced: forced) }
        guard rpm.count == count || rpm.count == 1 else {
            return .failure("expected \(count) rpm values (or 1 for all fans), got \(rpm.count)", forced: forced)
        }
        var applied: [Double] = []
        do {
            for i in 0..<count {
                let want = rpm.count == 1 ? rpm[0] : rpm[i]
                guard want.isFinite else { throw SMCWriteError.badPayload(key: "F\(i)Tg", reason: "non-finite") }
                _ = try hw.limits(fan: i)  // fail before any write if limits are unknown
            }
            forced = true  // from here on, failures must trigger a restore
            for i in 0..<count {
                try hw.setMode(fan: i, forced: true)
                applied.append(try hw.setTarget(fan: i, rpm: rpm.count == 1 ? rpm[0] : rpm[i]))
            }
            // Read back the mode: if something (e.g. thermalmonitord) silently reverted it, say so and give up.
            for i in 0..<count {
                let md = try? hw.inner.readNumber(SMCWriteGuard.modeKey(i))
                guard md == 1 else {
                    throw SMCWriteError.hardware(
                        "F\(i)Md reads back \(md.map { String(Int($0)) } ?? "nothing") after forcing; manual mode was overridden by the system")
                }
            }
            return .success(forced: true, applied: applied)
        } catch {
            log("set failed: \(error); restoring auto")
            if forced { _ = restoreAutoLocked() }
            return .failure("\(error)", forced: forced)
        }
    }

    private func readFans() -> [HelperFanInfo] {
        guard let n = try? hw.fanCount() else { return [] }
        return (0..<n).map { i in
            HelperFanInfo(
                index: i,
                minRPM: try? hw.inner.readNumber("F\(i)Mn"),
                maxRPM: try? hw.inner.readNumber("F\(i)Mx"),
                targetRPM: try? hw.inner.readNumber("F\(i)Tg"),
                mode: (try? hw.inner.readNumber("F\(i)Md")).flatMap { $0.isFinite ? Int(exactly: $0.rounded()) : nil })
        }
    }

    // MARK: Auto restore

    /// Sets every fan back to automatic. Returns true if all writes succeeded.
    @discardableResult
    public func restoreAuto() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return restoreAutoLocked()
    }

    /// Startup/shutdown variant: always writes Md=0 even if we believe nothing is forced.
    @discardableResult
    public func forceAutoUnconditionally() -> Bool {
        lock.lock(); defer { lock.unlock() }
        forced = true
        return restoreAutoLocked()
    }

    private func restoreAutoLocked(logErrors: Bool = true) -> Bool {
        var ok = true
        let n: Int
        do { n = try hw.rawFanCount() } catch { n = 0; ok = false }
        if n == 0 && ok {
            // Fanless: nothing to restore, and nothing may be left "forced".
            forced = false
            lastTickFailureLog = nil
            return true
        }
        for i in 0..<n {
            do { try hw.setMode(fan: i, forced: false) } catch {
                if logErrors { log("restore auto failed for fan \(i): \(error)") }
                ok = false
            }
        }
        if ok {
            forced = false
            lastTickFailureLog = nil
        }
        return ok
    }

    // MARK: Watchdog / connections

    /// Call periodically (e.g. every 250 ms). Restores auto if forced and silent for `watchdogTimeout`.
    public func tick() {
        lock.lock(); defer { lock.unlock() }
        let now = clock()
        guard forced, now - lastMessage >= watchdogTimeout else { return }
        let shouldLog = lastTickFailureLog.map { now - $0 >= tickFailureLogInterval } ?? true
        if shouldLog {
            log("watchdog: no message for \(watchdogTimeout)s, restoring auto")
        }
        if !restoreAutoLocked(logErrors: shouldLog) && shouldLog {
            lastTickFailureLog = now
        }
    }

    public func connectionOpened() {
        lock.lock(); connections += 1; lock.unlock()
    }

    /// When the last client disconnects while forced, hand fans back right away.
    public func connectionClosed() {
        lock.lock(); defer { lock.unlock() }
        connections = max(0, connections - 1)
        if connections == 0, forced {
            log("last client disconnected while forced, restoring auto")
            _ = restoreAutoLocked()
        }
    }

    public func shutdown() {
        lock.lock(); defer { lock.unlock() }
        shuttingDown = true
        _ = restoreAutoLocked()
        if !forced { return }
        _ = restoreAutoLocked()  // one retry
    }
}
