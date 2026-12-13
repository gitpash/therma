import Foundation
import Testing

@testable import ThermaCore

// MARK: - Helpers

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    func bump() { lock.lock(); n += 1; lock.unlock() }
}

final class MutableDate: @unchecked Sendable {
    private let lock = NSLock()
    private var d = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.lock(); defer { lock.unlock() }; return d }
    func advance(_ s: TimeInterval) { lock.lock(); d = d.addingTimeInterval(s); lock.unlock() }
}

struct FakeTransport: UpdateTransport {
    let calls: Counter
    let status: Int
    let body: Data
    func fetch(_ request: URLRequest) async throws -> (Data, Int) {
        calls.bump()
        return (body, status)
    }
}

struct FakeKeySource: SMCKeySource {
    var keys: [String: SMCKeyReading]
    func allKeyNames() throws -> [String] { Array(keys.keys) }
    func read(_ key: String) -> SMCKeyReading? { keys[key] }

    static func flt(_ key: String, _ v: Double) -> SMCKeyReading {
        let bits = Float(v).bitPattern
        let bytes = [UInt8(bits & 0xFF), UInt8((bits >> 8) & 0xFF), UInt8((bits >> 16) & 0xFF), UInt8(bits >> 24)]
        return SMCKeyReading(key: key, dataType: "flt ", dataSize: 4, rawBytes: bytes, doubleValue: Double(Float(v)), intValue: Int(v.rounded()))
    }
    static func ui8(_ key: String, _ v: Int) -> SMCKeyReading {
        SMCKeyReading(key: key, dataType: "ui8 ", dataSize: 1, rawBytes: [UInt8(v)], doubleValue: Double(v), intValue: v)
    }
}

let releaseJSON = """
    {"tag_name":"v0.2.0","html_url":"https://github.com/gitpash/therma/releases/tag/v0.2.0","draft":false,
     "prerelease":false,"assets":[{"name":"Therma-0.2.0-macos-arm64.zip",
     "browser_download_url":"https://github.com/gitpash/therma/releases/download/v0.2.0/Therma-0.2.0-macos-arm64.zip"}]}
    """

// MARK: - Peer credentials

@Suite struct PeerTests {
    @Test func rejectedPeerGetsNoService() throws {
        let path = NSTemporaryDirectory() + "t-peer-\(UUID().uuidString.prefix(6)).sock"
        let server = HelperServer(path: path, peerCheck: PeerPolicy.only([]), controller: FanController(writer: InMemorySMCWriter()))
        try server.start()
        defer { server.stop() }
        let client = ThermaHelperClient(path: path, timeout: 1)
        if case .success = client.sendBlocking(.ping) { Issue.record("peer should have been rejected") }
    }

    @Test func allowedPeerIsServed() throws {
        let path = NSTemporaryDirectory() + "t-peer-\(UUID().uuidString.prefix(6)).sock"
        let server = HelperServer(path: path, peerCheck: PeerPolicy.only([getuid()]), controller: FanController(writer: InMemorySMCWriter()))
        try server.start()
        defer { server.stop() }
        let client = ThermaHelperClient(path: path, timeout: 1)
        guard case .success(let r) = client.sendBlocking(.ping) else { Issue.record("expected success"); return }
        #expect(r.ok)
    }

    @Test func defaultPolicyAllowsRoot() {
        #expect(PeerPolicy.rootOrConsoleUser(0))
        #expect(!PeerPolicy.rootOrConsoleUser(uid_t.max - 1))
    }
}

// MARK: - Capability

@Suite struct CapabilityTests {
    @Test func fanlessNeverStaysForced() {
        let (c, w, _) = makeController(fans: 0)
        #expect(c.capability == .fanless)
        #expect(c.forceAutoUnconditionally())
        #expect(!c.isForced)
        #expect(c.restoreAuto())
        let r = c.handle(.set([3000]))
        #expect(!r.ok)
        #expect(!c.isForced)
        #expect(w.writes.isEmpty)
        let s = c.handle(.status)
        #expect(s.ok && s.capability == "fanless" && s.fanCapability == .fanless)
        #expect(s.fans?.isEmpty == true)
        #expect(c.handle(.auto).ok)
    }

    @Test func controllableReportsBuildAndCapability() {
        let (c, _, _) = makeController()
        let r = c.handle(.ping)
        #expect(r.fanCapability == .controllable)
        #expect(r.build == ThermaVersion.current)
    }

    @Test func wrongModeTypeIsUnsupportedAndRefusesWrites() {
        let w = InMemorySMCWriter()
        w.setKeyInfo("F0Md", type: "ui16", size: 2)
        let c = FanController(writer: w)
        guard case .unsupported(let reason) = c.capability else { Issue.record("expected unsupported"); return }
        #expect(reason.contains("F0Md"))
        let r = c.handle(.set([3000]))
        #expect(!r.ok)
        #expect(r.capability == "unsupported" && r.capabilityReason?.contains("F0Md") == true)
        #expect(w.writes.isEmpty)
    }

    @Test func invalidLimitsAreUnsupported() {
        let w = InMemorySMCWriter()
        w.setValue("F1Mn", 0)
        #expect(FanCapabilityProbe.probe(w).capability != .controllable)
    }

    @Test func missingFNumIsUnsupported() {
        let w = InMemorySMCWriter()
        w.removeValue("FNum")
        #expect(FanCapabilityProbe.probe(w).capability == .unsupported("FNum unreadable"))
    }

    @Test func ftstIsReportedButNeverWritten() {
        let w = InMemorySMCWriter(ftst: true)
        let c = FanController(writer: w)
        #expect(c.capability == .controllable)
        #expect(c.capabilityNotes.contains { $0.contains("Ftst") })
        _ = c.handle(.set([3000]))
        #expect(!w.writes.contains { $0.key == "Ftst" })
    }

    @Test func silentOverrideIsDetectedAndRestored() {
        let w = InMemorySMCWriter()
        w.setIgnoreModeWrites(true)
        let c = FanController(writer: w)
        let r = c.handle(.set([3000]))
        #expect(!r.ok)
        #expect(r.error?.contains("overridden") == true)
        #expect(!c.isForced)
        // restore wrote Md=0 as well
        #expect(w.writes.contains { $0.key == "F0Md" && $0.bytes == [0] })
    }

    @Test func capabilityWireRoundTrip() throws {
        let resp = HelperResponse.success(forced: false)
        var r = resp
        r.capability = "unsupported"; r.capabilityReason = "x"; r.build = "1.2.3"
        let data = HelperProtocol.encode(r).dropLast()
        let back = try JSONDecoder().decode(HelperResponse.self, from: Data(data))
        #expect(back.fanCapability == .unsupported("x"))
        #expect(back.build == "1.2.3")
        // old helpers (no capability fields) still decode
        let old = try JSONDecoder().decode(HelperResponse.self, from: Data(#"{"ok":true,"version":1}"#.utf8))
        #expect(old.capability == nil && old.build == nil)
    }
}

// MARK: - Monitor key selection

@Suite struct KeySelectionTests {
    @Test func curatedWinsWhenPresent() {
        #expect(SensorKeySelection.curated(from: ["Tp01", "TA0P", "Te02", "Tf05"]) == ["Tp01", "Te02"])
    }

    @Test func genericFallbackFiltersByRangeTypeAndPrefix() {
        let table: [String: (type: String, value: Double?)] = [
            "TA0P": ("flt ", 35), "TZ1x": ("flt ", 5), "TW0P": ("sp78", 40), "Tf01": ("flt ", 50),
            "TQ0P": ("ui8 ", 40), "TN0P": ("flt ", .nan), "FNum": ("ui8 ", 2),
        ]
        let keys = Array(table.keys)
        let picked = SensorKeySelection.generic(from: keys) { table[$0] }.sorted()
        #expect(picked == ["TA0P", "TW0P"])
    }

    @Test func otherGroupFeedsControlTemp() {
        let groups = SensorGrouping.groups(from: [("TA0P", 40), ("TB9Z", 55)], fallback: .other)
        #expect(groups.count == 1 && groups[0].group == .other && groups[0].maximum == 55)
        let snap = SensorSnapshot(
            date: .now, groups: groups, fans: [], thermalState: "nominal", battery: nil, smart: nil, error: nil)
        #expect(snap.controlTemp == 55)
        #expect(snap.cpuMax == 55)
        #expect(SensorGrouping.groups(from: [("TA0P", 40)]).isEmpty)  // no fallback: still ignored
    }
}

// MARK: - Compatibility report

@Suite struct ReportTests {
    @Test func buildsSanitizedReport() throws {
        var keys: [String: SMCKeyReading] = [:]
        func put(_ r: SMCKeyReading) { keys[r.key] = r }
        put(FakeKeySource.ui8("FNum", 1))
        put(FakeKeySource.ui8("Ftst", 0))
        put(FakeKeySource.flt("F0Ac", 1200)); put(FakeKeySource.flt("F0Mn", 1000))
        put(FakeKeySource.flt("F0Mx", 5000)); put(FakeKeySource.flt("F0Tg", 1000))
        put(FakeKeySource.ui8("F0Md", 0)); put(FakeKeySource.ui8("F0md", 0))
        put(FakeKeySource.flt("Tp01", 50)); put(FakeKeySource.flt("Tp02", 52)); put(FakeKeySource.flt("Te01", 40))
        put(FakeKeySource.flt("TA0P", 30)); put(FakeKeySource.flt("Tf05", 90))
        let env = ReportEnvironment(
            model: "Mac99,1", arch: "arm64", macOS: "15.0.0", thermalState: "nominal", batteryPresent: true, smartPresent: false)
        let rep = CompatibilityReportBuilder.build(source: FakeKeySource(keys: keys), env: env, version: "9.9.9")
        #expect(rep.model == "Mac99,1" && rep.thermaVersion == "9.9.9")
        #expect(rep.fnum?.value == "1")
        #expect(rep.ftst?.type == "ui8 ")
        #expect(rep.fans.count == 1)
        #expect(rep.fans[0].mn?.value == "1000" && rep.fans[0].md?.size == 1 && rep.fans[0].lowercaseMdPresent)
        #expect(!rep.fanStatusKeyPresent)
        let p = try #require(rep.sensorGroups.first { $0.group == "CPU P-cores" })
        #expect(p.count == 2 && p.keys == ["Tp01", "Tp02"])
        #expect(rep.unmatchedTempKeys.map(\.key) == ["TA0P", "Tf05"])
        #expect(rep.unmatchedTempKeys[0].type == "flt ")
        #expect(rep.batteryPresent && !rep.smartPresent)
        // round trip + renderers
        let data = Data(rep.json().utf8)
        #expect(try JSONDecoder().decode(CompatibilityReport.self, from: data) == rep)
        let md = rep.combined()
        #expect(md.contains("Mac99,1") && md.contains("Tp01") && md.contains("```json"))
        let lowered = (rep.json() + md).lowercased()
        #expect(!lowered.contains("serial") && !lowered.contains(NSUserName().lowercased()) || NSUserName().count < 4)
    }

    @Test func emptySourceDoesNotCrash() {
        let env = ReportEnvironment(model: "x", arch: "arm64", macOS: "1.0.0", thermalState: "n", batteryPresent: false, smartPresent: false)
        let rep = CompatibilityReportBuilder.build(source: FakeKeySource(keys: [:]), env: env)
        #expect(rep.fans.isEmpty && rep.sensorGroups.isEmpty && rep.fnum == nil)
        _ = rep.combined()
    }
}

// MARK: - Self-test

@Suite struct SelfTestTests {
    @Test func passesOnHealthyFakeAndRestoresAuto() {
        let w = InMemorySMCWriter()
        let res = SelfTest(writer: w, hold: 0, sleep: { _ in }).run()
        #expect(res.passed, "\(res.render())")
        #expect(w.value("F0Md") == 0 && w.value("F1Md") == 0)
        #expect(res.render().contains("RESULT: PASS"))
    }

    @Test func failsButStillRestoresWhenSystemOverridesMode() {
        let w = InMemorySMCWriter()
        w.setIgnoreModeWrites(true)
        let res = SelfTest(writer: w, hold: 0, sleep: { _ in }).run()
        #expect(!res.passed)
        #expect(res.render().contains("RESULT: FAIL"))
        #expect(w.value("F0Md") == 0)
    }

    @Test func failingWritesStillAttemptRestore() {
        let w = InMemorySMCWriter()
        w.setFailing(true)
        let res = SelfTest(writer: w, hold: 0, sleep: { _ in }).run()
        #expect(!res.passed)
        #expect(w.value("F0Md") == 0)
    }

    @Test func fanlessFailsWithoutWrites() {
        let w = InMemorySMCWriter(fans: 0)
        let res = SelfTest(writer: w, hold: 0, sleep: { _ in }).run()
        #expect(!res.passed)
        #expect(w.writes.isEmpty)
    }
}

// MARK: - Installer

@Suite struct InstallerTests {
    @Test func quoting() {
        #expect(HelperInstaller.shellQuote("/a b/c") == "'/a b/c'")
        #expect(HelperInstaller.shellQuote("/a'b") == "'/a'\\''b'")
        #expect(HelperInstaller.appleScriptLiteral(#"a"b\c"#) == #""a\"b\\c""#)
    }

    @Test func commandForHostilePath() throws {
        let dir = "/Volumes/x'; rm -rf / #\"/Therma.app/Contents/Resources"
        let args = try #require(HelperInstaller.osascriptArguments(.install, resourcesDir: dir))
        #expect(args.count == 2 && args[0] == "-e")
        // The path survives as one quoted word: shell quote closes/reopens around the single quote.
        #expect(args[1].contains(#"/bin/bash '/Volumes/x'\\''; rm -rf / #\"/Therma.app/Contents/Resources/install-helper.sh'"#))
        #expect(args[1].hasSuffix("with administrator privileges"))
    }

    @Test func rejectsControlCharsAndRelativePaths() {
        #expect(HelperInstaller.shellCommand(.install, resourcesDir: "/a\nb") == nil)
        #expect(HelperInstaller.shellCommand(.uninstall, resourcesDir: "relative/dir") == nil)
        #expect(HelperInstaller.shellCommand(.uninstall, resourcesDir: "/ok")?.hasSuffix("/ok/uninstall-helper.sh'") == true)
    }

    @Test func outcomeClassification() {
        #expect(HelperInstaller.classify(exitCode: 0, stdout: "ok\n", stderr: "") == .success("ok"))
        #expect(HelperInstaller.classify(exitCode: 1, stdout: "", stderr: "execution error: User canceled. (-128)") == .cancelled)
        #expect(HelperInstaller.classify(exitCode: 1, stdout: "", stderr: "boom\n") == .failure("boom"))
    }
}

// MARK: - Updates

@Suite struct UpdateTests {
    func makeDefaults() -> UserDefaults {
        let d = UserDefaults(suiteName: "therma.test.\(UUID().uuidString)")!
        return d
    }

    @Test func semverParsingAndOrdering() throws {
        #expect(SemVer("v1.2.3") == SemVer(1, 2, 3))
        #expect(SemVer("1.2") == SemVer(1, 2, 0))
        #expect(SemVer("dev") == nil && SemVer("abc1234") == nil && SemVer("1.x.3") == nil)
        #expect(try #require(SemVer("0.1.0-5-gabc123-dirty")).prerelease.isEmpty)
        #expect(try #require(SemVer("1.0.0-rc.1")).prerelease == ["rc", "1"])
        #expect(SemVer("0.9.9")! < SemVer("0.10.0")!)
        #expect(SemVer("1.0.0-rc.1")! < SemVer("1.0.0")!)
        #expect(SemVer("1.0.0-rc.2")! < SemVer("1.0.0-rc.10")!)
        #expect(SemVer("1.0.0-alpha")! < SemVer("1.0.0-alpha.1")!)
        #expect(!(SemVer("1.0.0")! < SemVer("1.0.0")!))
    }

    @Test func parsesReleasePayload() throws {
        let rel = try #require(UpdateChecker.parse(Data(releaseJSON.utf8)))
        #expect(rel.tag == "v0.2.0" && rel.version == SemVer(0, 2, 0))
        #expect(rel.pageURL.absoluteString == "https://github.com/gitpash/therma/releases/tag/v0.2.0")
        #expect(rel.assets.map(\.name) == ["Therma-0.2.0-macos-arm64.zip"])
        #expect(UpdateChecker.parse(Data("{}".utf8)) == nil)
        #expect(UpdateChecker.parse(Data(releaseJSON.replacingOccurrences(of: "https://github.com", with: "https://evil.example").utf8)) == nil)
        #expect(UpdateChecker.parse(Data(releaseJSON.replacingOccurrences(of: "\"draft\":false", with: "\"draft\":true").utf8)) == nil)
    }

    @Test func availableThenRateLimited() async {
        let calls = Counter(), date = MutableDate()
        let checker = UpdateChecker(
            currentVersion: "0.1.0", transport: FakeTransport(calls: calls, status: 200, body: Data(releaseJSON.utf8)),
            defaults: makeDefaults(), now: { date.now })
        guard case .available(let rel) = await checker.checkIfDue() else { Issue.record("expected update"); return }
        #expect(rel.version == SemVer(0, 2, 0))
        #expect(await checker.checkIfDue() == .skipped("checked recently"))
        #expect(calls.value == 1)
        date.advance(25 * 3600)
        if case .available = await checker.checkIfDue() {} else { Issue.record("expected second check") }
        #expect(calls.value == 2)
    }

    @Test func upToDateAndDevBuilds() async {
        let calls = Counter()
        let t = FakeTransport(calls: calls, status: 200, body: Data(releaseJSON.utf8))
        let same = UpdateChecker(currentVersion: "v0.2.0", transport: t, defaults: makeDefaults())
        #expect(await same.checkIfDue() == .upToDate)
        let newer = UpdateChecker(currentVersion: "0.3.0-4-gdeadbee", transport: t, defaults: makeDefaults())
        #expect(await newer.checkIfDue() == .upToDate)
        let dev = UpdateChecker(currentVersion: "dev", transport: t, defaults: makeDefaults())
        #expect(await dev.checkIfDue() == .skipped("development build"))
        #expect(calls.value == 2)
    }

    @Test func optOutIsPersistedAndRespected() async {
        let calls = Counter()
        let defaults = makeDefaults()
        let checker = UpdateChecker(
            currentVersion: "0.1.0", transport: FakeTransport(calls: calls, status: 200, body: Data(releaseJSON.utf8)), defaults: defaults)
        #expect(checker.isEnabled)
        checker.isEnabled = false
        #expect(await checker.checkIfDue() == .skipped("update checks disabled"))
        #expect(calls.value == 0)
        let again = UpdateChecker(currentVersion: "0.1.0", transport: FakeTransport(calls: calls, status: 200, body: Data()), defaults: defaults)
        #expect(!again.isEnabled)
    }

    @Test func failuresBackOffButDoNotBlockForADay() async {
        let calls = Counter(), date = MutableDate()
        let checker = UpdateChecker(
            currentVersion: "0.1.0", transport: FakeTransport(calls: calls, status: 403, body: Data()),
            defaults: makeDefaults(), now: { date.now })
        #expect(await checker.checkIfDue() == .failed("HTTP 403"))
        #expect(await checker.checkIfDue() == .skipped("retrying later"))
        date.advance(3700)
        #expect(await checker.checkIfDue() == .failed("HTTP 403"))
        #expect(calls.value == 2)
    }
}
