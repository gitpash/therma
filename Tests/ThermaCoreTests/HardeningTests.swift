import Foundation
import Testing

@testable import ThermaCore

// MARK: - Helpers

private func connectUnixSocket(_ path: String, timeoutSec: Int = 2) -> Int32 {
    let s = socket(AF_UNIX, SOCK_STREAM, 0)
    guard s >= 0 else { return -1 }
    var one: Int32 = 1
    setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    var tv = timeval(tv_sec: timeoutSec, tv_usec: 0)
    setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
        for (i, b) in bytes.enumerated() { raw[i] = b }
        raw[bytes.count] = 0
    }
    let r = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard r == 0 else { close(s); return -1 }
    return s
}

private func readLine(from fd: Int32) -> String? {
    var buf = Data()
    var tmp = [UInt8](repeating: 0, count: 512)
    while buf.count < 65_536 {
        let n = read(fd, &tmp, tmp.count)
        if n <= 0 { return buf.isEmpty ? nil : String(decoding: buf, as: UTF8.self) }
        buf.append(tmp, count: n)
        if let nl = buf.firstIndex(of: 0x0A) {
            return String(decoding: buf.subdata(in: buf.startIndex..<nl), as: UTF8.self)
        }
    }
    return nil
}

private func writeAll(_ bytes: [UInt8], to fd: Int32) -> Bool {
    var off = 0
    while off < bytes.count {
        let n = bytes.withUnsafeBytes { raw in
            write(fd, raw.baseAddress!.advanced(by: off), bytes.count - off)
        }
        if n <= 0 { return false }
        off += n
    }
    return true
}

// MARK: - FanController Hardening

@Suite struct HardeningControllerTests {
    @Test func connectionOpenedDoesNotResetWatchdog() {
        let (c, w, clock) = makeController(watchdog: 6)
        #expect(c.handle(.set([4000])).ok)
        clock.advance(5.0)
        // Opening a new silent connection must NOT refresh lastMessage.
        c.connectionOpened()
        clock.advance(1.5)
        c.tick()
        #expect(!c.isForced)
        #expect(w.value("F0Md") == 0 && w.value("F1Md") == 0)
    }

    @Test func shutdownRejectsSubsequentSetCommands() {
        let (c, w, _) = makeController()
        #expect(c.handle(.set([4000])).ok)
        c.shutdown()
        #expect(!c.isForced)
        w.clearWrites()

        let rejected = c.handle(.set([5000]))
        #expect(!rejected.ok)
        #expect(rejected.error?.contains("shutting down") == true)
        #expect(!c.isForced)
        #expect(w.writes.isEmpty)
    }

    @Test func forwardSleepJumpTriggersImmediateWatchdogRestore() {
        let (c, w, clock) = makeController(watchdog: 6)
        #expect(c.handle(.set([4500])).ok)
        #expect(c.isForced)
        // Simulate macOS sleep for 1 hour (+3600s monotonic raw jump).
        clock.advance(3600)
        c.tick()
        #expect(!c.isForced)
        #expect(w.value("F0Md") == 0 && w.value("F1Md") == 0)
    }

    @Test func tickFailureLogsAreRateLimited() {
        let clock = TestClock()
        let w = InMemorySMCWriter()
        final class LogBox: @unchecked Sendable {
            let lock = NSLock()
            var lines: [String] = []
            func append(_ s: String) { lock.lock(); lines.append(s); lock.unlock() }
            var count: Int { lock.lock(); defer { lock.unlock() }; return lines.count }
        }
        let logs = LogBox()
        let c = FanController(writer: w, watchdogTimeout: 6, clock: clock.fn, log: { logs.append($0) })

        #expect(c.handle(.set([4000])).ok)
        w.setFailing(true)
        clock.advance(7)
        c.tick()
        let afterFirst = logs.count
        #expect(afterFirst >= 1)

        // Rapid ticks within 30s must NOT emit additional log lines.
        for _ in 0..<20 {
            clock.advance(1)
            c.tick()
        }
        #expect(logs.count == afterFirst)

        // After 30s elapsed, one more log burst is allowed.
        clock.advance(15)
        c.tick()
        #expect(logs.count > afterFirst)
    }

    @Test func asymmetricMultiFanClamping() {
        let w = InMemorySMCWriter(fans: 2, minRPM: 1200, maxRPM: 4500)
        w.setValue("F1Mn", 2000)
        w.setValue("F1Mx", 6800)
        let c = FanController(writer: w)

        let r = c.handle(.set([500, 9000]))
        #expect(r.ok)
        #expect(r.applied == [1200, 6800])
        #expect(w.value("F0Tg") == 1200)
        #expect(w.value("F1Tg") == 6800)

        let r2 = c.handle(.set([5000, 1500]))
        #expect(r2.ok)
        #expect(r2.applied == [4500, 2000])
    }
}

// MARK: - HelperServer Hardening & Integration

@Suite(.serialized) struct HardeningServerTests {
    func tempPath(_ suffix: String = "sock") -> String {
        "/tmp/therma-hard-\(UInt32.random(in: 0...UInt32.max)).\(suffix)"
    }

    @Test func refusesToUnlinkRegularFileOrSymlink() throws {
        let regPath = tempPath("txt")
        defer { unlink(regPath) }
        try Data("keep me".utf8).write(to: URL(fileURLWithPath: regPath))

        let s1 = HelperServer(path: regPath, peerCheck: allowCurrentUser, controller: FanController(writer: InMemorySMCWriter()))
        #expect(throws: HelperServerError.self) { try s1.start() }
        #expect(FileManager.default.fileExists(atPath: regPath))

        let linkPath = tempPath("link")
        defer { unlink(linkPath) }
        #expect(symlink(regPath, linkPath) == 0)
        let s2 = HelperServer(path: linkPath, peerCheck: allowCurrentUser, controller: FanController(writer: InMemorySMCWriter()))
        #expect(throws: HelperServerError.self) { try s2.start() }
        var st = stat()
        #expect(lstat(linkPath, &st) == 0)
    }

    @Test func doubleStartRejected() throws {
        let path = tempPath()
        let server = HelperServer(path: path, peerCheck: allowCurrentUser, controller: FanController(writer: InMemorySMCWriter()))
        try server.start()
        defer { server.stop() }
        #expect(throws: HelperServerError.self) { try server.start() }
    }

    @Test func concurrentMultiClientStress() async throws {
        let path = tempPath()
        let w = InMemorySMCWriter()
        let server = HelperServer(path: path, peerCheck: allowCurrentUser, controller: FanController(writer: w))
        try server.start()
        defer { server.stop() }

        await withTaskGroup(of: Bool.self) { group in
            for i in 0..<6 {
                group.addTask {
                    let client = ThermaHelperClient(path: path, timeout: 2.0)
                    defer { client.disconnect() }
                    for step in 0..<10 {
                        let req: HelperRequest
                        switch (i + step) % 4 {
                        case 0: req = .ping
                        case 1: req = .status
                        case 2: req = .set([Double(2500 + i * 200)])
                        default: req = .auto
                        }
                        let res = await client.send(req)
                        guard case .success(let resp) = res, resp.ok else { return false }
                    }
                    return true
                }
            }
            var allOK = true
            for await ok in group { allOK = allOK && ok }
            #expect(allOK)
        }
    }

    @Test func idleClientEvictionFreesSlots() throws {
        let path = tempPath()
        let server = HelperServer(
            path: path,
            peerCheck: allowCurrentUser, controller: FanController(writer: InMemorySMCWriter()),
            clientIdleTimeout: 0.25
        )
        try server.start()
        defer { server.stop() }

        // Saturate all 8 maxClients slots with silent idle connections.
        var idleFDs: [Int32] = []
        defer { for fd in idleFDs where fd >= 0 { close(fd) } }
        for _ in 0..<8 {
            let fd = connectUnixSocket(path)
            #expect(fd >= 0)
            idleFDs.append(fd)
        }

        // Wait for idle timeout eviction.
        Thread.sleep(forTimeInterval: 0.55)

        // A new client must now be accepted and answered cleanly.
        let client = ThermaHelperClient(path: path, timeout: 1.5)
        defer { client.disconnect() }
        let res = client.sendBlocking(.ping)
        #expect((try? res.get().ok) == true)
    }

    @Test func partialChunkedReadAndPipelinedLines() throws {
        let path = tempPath()
        let server = HelperServer(path: path, peerCheck: allowCurrentUser, controller: FanController(writer: InMemorySMCWriter()))
        try server.start()
        defer { server.stop() }

        let fd = connectUnixSocket(path)
        #expect(fd >= 0)
        defer { close(fd) }

        // 1. Chunked read split across two writes with a pause.
        #expect(writeAll(Array(#"{"cmd":"#.utf8), to: fd))
        Thread.sleep(forTimeInterval: 0.05)
        #expect(writeAll(Array("\"ping\"}\n".utf8), to: fd))
        let r1 = readLine(from: fd)
        #expect(r1?.contains(#""ok":true"#) == true)

        // 2. Pipelined multi-line buffer in a single write.
        let pipelined = "{\"cmd\":\"ping\"}\n{\"cmd\":\"status\"}\n"
        #expect(writeAll(Array(pipelined.utf8), to: fd))
        var buf = Data()
        var tmp = [UInt8](repeating: 0, count: 1024)
        var lines: [String] = []
        while lines.count < 2 {
            let n = read(fd, &tmp, tmp.count)
            #expect(n > 0)
            buf.append(tmp, count: n)
            while let nl = buf.firstIndex(of: 0x0A) {
                lines.append(String(decoding: buf.subdata(in: buf.startIndex..<nl), as: UTF8.self))
                buf.removeSubrange(buf.startIndex...nl)
            }
        }
        #expect(lines.count == 2)
        #expect(lines[0].contains(#""ok":true"#))
        #expect(lines[1].contains(#""fans""#))
    }

    @Test func oversizedLineWithNewlineClosesConnection() throws {
        let path = tempPath()
        let server = HelperServer(path: path, peerCheck: allowCurrentUser, controller: FanController(writer: InMemorySMCWriter()))
        try server.start()
        defer { server.stop() }

        let fd = connectUnixSocket(path)
        #expect(fd >= 0)
        defer { close(fd) }

        let huge = String(repeating: "a", count: HelperProtocol.maxLineBytes + 50) + "\n"
        #expect(writeAll(Array(huge.utf8), to: fd))
        let resp = readLine(from: fd)
        #expect(resp?.contains("too long") == true)

        // Server must close the connection immediately after .tooLong.
        var byte: UInt8 = 0
        let n = read(fd, &byte, 1)
        #expect(n == 0, "expected EOF after oversized line, got \(n)")
    }

    @Test func fuzzAndMalformedInputs() throws {
        // Direct parser fuzz checks.
        let badPayloads: [Data] = [
            Data([0xFF, 0xFE, 0xFD]),
            Data([0x7B, 0x00, 0x7D]),
            Data(#"{"cmd":"set","rpm":[1e999]}"#.utf8),
            Data(#"{"cmd":"set","rpm":[-1]}"#.utf8),
            Data(#"{"cmd":"set","rpm":[NaN]}"#.utf8),
            Data(#"{"cmd":"set","rpm":[Infinity]}"#.utf8),
        ]
        for payload in badPayloads {
            if case .success = HelperProtocol.parse(line: payload) {
                Issue.record("expected parse failure for payload \(payload)")
            }
        }

        // Over real socket: server must stay alive and reject malformed bytes without writing SMC.
        let path = tempPath()
        let w = InMemorySMCWriter()
        let server = HelperServer(path: path, peerCheck: allowCurrentUser, controller: FanController(writer: w))
        try server.start()
        defer { server.stop() }

        let fd = connectUnixSocket(path)
        #expect(fd >= 0)
        defer { close(fd) }

        var rawPacket = Data([0xFF, 0xFE, 0x0A])
        rawPacket.append(contentsOf: [0x7B, 0x00, 0x7D, 0x0A])
        rawPacket.append(Data("{\"cmd\":\"set\",\"rpm\":[1e999]}\n".utf8))
        rawPacket.append(Data("{\"cmd\":\"ping\"}\n".utf8))
        #expect(writeAll(Array(rawPacket), to: fd))

        var buf = Data()
        var tmp = [UInt8](repeating: 0, count: 1024)
        var lines: [String] = []
        while lines.count < 4 {
            let n = read(fd, &tmp, tmp.count)
            #expect(n > 0)
            buf.append(tmp, count: n)
            while let nl = buf.firstIndex(of: 0x0A) {
                lines.append(String(decoding: buf.subdata(in: buf.startIndex..<nl), as: UTF8.self))
                buf.removeSubrange(buf.startIndex...nl)
            }
        }
        #expect(lines[0].contains(#""ok":false"#))
        #expect(lines[1].contains(#""ok":false"#))
        #expect(lines[2].contains(#""ok":false"#))
        #expect(lines[3].contains(#""ok":true"#))
        #expect(w.writes.isEmpty)
    }
}

// MARK: - Policy, Clock Jumps & Asymmetric Fans

@Suite struct HardeningPolicyTests {
    func fraction(_ d: FanDecision) -> Double? { if case .fraction(let f) = d { return f }; return nil }

    @Test func backwardClockJumpDoesNotDeadlockDwell() {
        var e = FanPolicyEngine()
        // Ramp up to 1.0 at t = 1000..1008.
        for i in 0..<5 { _ = e.evaluate(profile: .smart, temp: 92, now: 1000 + Double(i) * 2) }
        #expect(e.currentFraction == 1.0)

        // Clock jumps backward to t = 50: minDwell must NOT deadlock waiting for t = 1018.
        let afterJump = fraction(e.evaluate(profile: .smart, temp: 50, now: 50))
        #expect(afterJump == 0.9)
    }

    @Test func performanceToSilentClampsImmediately() {
        var e = FanPolicyEngine()
        var t = 0.0
        for _ in 0..<5 { _ = e.evaluate(profile: .performance, temp: 90, now: t); t += 2 }
        #expect(e.currentFraction == 1.0)

        // Switching to Silent (maxFraction = 0.20) must clamp immediately on the very next evaluation.
        let switched = fraction(e.evaluate(profile: .silent, temp: 85, now: t))
        #expect(switched != nil && abs(switched! - 0.20) < 1e-9)
    }

    @Test func steppingDownBelowCurveStartTransitionsDirectlyToAuto() {
        var cfg = HysteresisConfig()
        cfg.tempAlpha = 1.0  // disable EMA for deterministic step check
        var e = FanPolicyEngine(config: cfg)

        // Smart at 62°C -> fraction ~ 0.0417 (< maxStepDown 0.10).
        let up = fraction(e.evaluate(profile: .smart, temp: 62, now: 0))
        #expect(up != nil && up! > 0 && up! < cfg.maxStepDown)

        // Drop well below curve start (60°C) after dwell: must go directly to .auto, not linger at 0.0.
        let down = e.evaluate(profile: .smart, temp: 40, now: 15)
        #expect(down == .auto)
        #expect(e.currentFraction == nil)
    }

    @Test func asymmetricFansRPMsAndInvalidLimitsFallback() {
        let asym = [FanLimits(min: 1200, max: 4500), FanLimits(min: 2000, max: 6800)]
        let mid = ThermaBrain.rpms(fraction: 0.5, fans: asym)
        #expect(mid == [2850, 4400])

        var s = ThermaSettings()
        s.profile = .performance
        var brain = ThermaBrain(settings: s)
        let bad = [FanLimits(min: 0, max: 6800), FanLimits(min: 2000, max: 6800)]
        let out = brain.step(ControlInput(now: 0, controlTemp: 85, fans: bad, helperReachable: true))
        #expect(out.command == .auto)
    }
}

// MARK: - SMC Decode, BatteryInfo & SettingsStore

@Suite struct DecodeAndMaintenanceTests {
    private func floatBytes(_ f: Float) -> [UInt8] {
        let b = f.bitPattern
        return [UInt8(b & 0xFF), UInt8((b >> 8) & 0xFF), UInt8((b >> 16) & 0xFF), UInt8((b >> 24) & 0xFF)]
    }

    @Test func smcDecodeValueAllTypesAndEdgeCases() {
        // flt : 0, -0, normal, NaN, +Inf, -Inf, 1e25 (must NOT crash Int conversion!)
        let z = SMCClient.decodeValue(dataType: "flt ", bytes: floatBytes(0))
        #expect(z.0 == 0 && z.1 == 0)

        let nz = SMCClient.decodeValue(dataType: "flt ", bytes: floatBytes(-0.0))
        #expect(nz.0 == 0 && nz.1 == 0)

        let normal = SMCClient.decodeValue(dataType: "flt ", bytes: floatBytes(65.6))
        #expect(abs((normal.0 ?? 0) - 65.6) < 0.01 && normal.1 == 66)

        let nanVal = SMCClient.decodeValue(dataType: "flt ", bytes: floatBytes(.nan))
        #expect(nanVal.0?.isNaN == true && nanVal.1 == nil)

        let infVal = SMCClient.decodeValue(dataType: "flt ", bytes: floatBytes(.infinity))
        #expect(infVal.0 == .infinity && infVal.1 == nil)

        let hugeVal = SMCClient.decodeValue(dataType: "flt ", bytes: floatBytes(1e25))
        #expect(hugeVal.0?.isFinite == true && hugeVal.1 == nil)

        // sp78 (signed 8.8 fixed-point, big-endian)
        let spPos = SMCClient.decodeValue(dataType: "sp78", bytes: [0x2A, 0x80])  // 42.5
        #expect(spPos.0 == 42.5 && spPos.1 == 43)
        let spNeg = SMCClient.decodeValue(dataType: "sp78", bytes: [0xFE, 0x80])  // -1.5
        #expect(spNeg.0 == -1.5 && spNeg.1 == -2)

        // fpe2 (unsigned 14.2 fixed-point, big-endian)
        let fpe = SMCClient.decodeValue(dataType: "fpe2", bytes: [0x27, 0x10])  // 10000 / 4 = 2500.0
        #expect(fpe.0 == 2500.0 && fpe.1 == 2500)

        // si8 , si16, ui16, ui32, flag
        #expect(SMCClient.decodeValue(dataType: "si8 ", bytes: [0xFB]).1 == -5)
        #expect(SMCClient.decodeValue(dataType: "si16", bytes: [0xFF, 0xF6]).1 == -10)
        #expect(SMCClient.decodeValue(dataType: "ui16", bytes: [0x01, 0x02]).1 == 258)
        #expect(SMCClient.decodeValue(dataType: "ui32", bytes: [0x00, 0x00, 0x09, 0x7D]).1 == 2429)
        #expect(SMCClient.decodeValue(dataType: "flag", bytes: [0x01]).1 == 1)

        // Truncated bytes & unknown type
        #expect(SMCClient.decodeValue(dataType: "flt ", bytes: [0x00, 0x00]).0 == nil)
        #expect(SMCClient.decodeValue(dataType: "sp78", bytes: [0x2A]).0 == nil)
        #expect(SMCClient.decodeValue(dataType: "ui32", bytes: [0x00, 0x01]).0 == nil)
        #expect(SMCClient.decodeValue(dataType: "xxxx", bytes: [0x01, 0x02, 0x03, 0x04]).0 == nil)
    }

    @Test func batteryHealthDoesNotFallbackToPercentageMaxCapacity() {
        let noRaw = BatteryInfo(
            cycleCount: 338,
            designCapacity: 6000,
            appleRawMaxCapacity: nil,
            maxCapacity: 100,
            currentCapacity: 100,
            appleRawCurrentCapacity: nil,
            temperatureCelsius: 25.0,
            isCharging: false,
            externalConnected: true,
            voltageMilliVolts: 12600,
            amperageMilliAmps: 0
        )
        #expect(noRaw.healthPercent == nil)

        let withRaw = BatteryInfo(
            cycleCount: 338,
            designCapacity: 6000,
            appleRawMaxCapacity: 5400,
            maxCapacity: 100,
            currentCapacity: 100,
            appleRawCurrentCapacity: nil,
            temperatureCelsius: 25.0,
            isCharging: false,
            externalConnected: true,
            voltageMilliVolts: 12600,
            amperageMilliAmps: 0
        )
        #expect(withRaw.healthPercent == 90.0)
    }

    @Test func settingsStoreBacksUpCorruptJSONAndReturnsDefaults() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("therma-corrupt-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let settingsURL = dir.appendingPathComponent("settings.json")
        let corruptData = Data("{ not valid json".utf8)
        try corruptData.write(to: settingsURL)

        let store = SettingsStore(url: settingsURL)
        let loaded = store.load()
        #expect(loaded == ThermaSettings())

        let backupURL = settingsURL.appendingPathExtension("corrupt")
        #expect(FileManager.default.fileExists(atPath: backupURL.path))
        #expect(try Data(contentsOf: backupURL) == corruptData)
    }
}
