import Foundation
import Testing

@testable import ThermaCore

private struct RoutingTransport: UpdateTransport {
    let routes: [URL: (Data, Int)]
    func fetch(_ request: URLRequest) async throws -> (Data, Int) {
        guard let url = request.url, let resp = routes[url] else {
            return (Data(), 404)
        }
        return resp
    }
}

private final class PhaseRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var phases: [UpdateInstallPhase] = []
    func record(_ phase: UpdateInstallPhase) {
        lock.lock()
        phases.append(phase)
        lock.unlock()
    }
    var values: [UpdateInstallPhase] {
        lock.lock()
        defer { lock.unlock() }
        return phases
    }
}

@Suite struct UpdateInstallerTests {
    private let pageURL = URL(string: "https://github.com/gitpash/therma/releases/tag/v0.2.0")!
    private let arm64ZipURL = URL(string: "https://github.com/gitpash/therma/releases/download/v0.2.0/Therma-0.2.0-macos-arm64.zip")!
    private let genericZipURL = URL(string: "https://github.com/gitpash/therma/releases/download/v0.2.0/Therma-0.2.0.zip")!
    private let sumsURL = URL(string: "https://github.com/gitpash/therma/releases/download/v0.2.0/SHA256SUMS.txt")!

    /// Creates a real zip archive containing `Therma.app` using `/usr/bin/ditto -ck --keepParent`.
    private func makeMiniAppZip(
        bundleID: String = ThermaIdentifiers.appBundleID,
        includeExecutable: Bool = true
    ) throws -> Data {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("therma-ziptest-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        let appDir = work.appendingPathComponent("Therma.app", isDirectory: true)
        let macOSDir = appDir.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try fm.createDirectory(at: macOSDir, withIntermediateDirectories: true)

        if includeExecutable {
            let execURL = macOSDir.appendingPathComponent("ThermaApp")
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: execURL)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: execURL.path)
        }

        let plist: [String: Any] = [
            "CFBundleIdentifier": bundleID,
            "CFBundleExecutable": "ThermaApp",
            "CFBundleShortVersionString": "0.2.0",
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: appDir.appendingPathComponent("Contents/Info.plist"))

        let zipURL = work.appendingPathComponent("Therma-0.2.0-macos-arm64.zip")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = ["-c", "-k", "--keepParent", appDir.path, zipURL.path]
        try proc.run()
        proc.waitUntilExit()
        #expect(proc.terminationStatus == 0)

        return try Data(contentsOf: zipURL)
    }

    // MARK: - selectAssets

    @Test func selectAssetsHappyPathAndFallback() {
        let release = ReleaseInfo(
            tag: "v0.2.0",
            version: SemVer(0, 2, 0),
            pageURL: pageURL,
            assets: [
                ReleaseAsset(name: "Therma-0.2.0.zip", url: genericZipURL),
                ReleaseAsset(name: "Therma-0.2.0-macos-arm64.zip", url: arm64ZipURL),
                ReleaseAsset(name: "SHA256SUMS.txt", url: sumsURL),
            ]
        )
        let res = UpdateInstaller.selectAssets(from: release)
        #expect(res == .success(UpdateAssets(
            appZip: ReleaseAsset(name: "Therma-0.2.0-macos-arm64.zip", url: arm64ZipURL),
            checksums: ReleaseAsset(name: "SHA256SUMS.txt", url: sumsURL)
        )))

        // Fallback to generic Therma-*.zip when arm64 zip is absent
        let fallbackRelease = ReleaseInfo(
            tag: "v0.2.0",
            version: SemVer(0, 2, 0),
            pageURL: pageURL,
            assets: [
                ReleaseAsset(name: "Therma-0.2.0.zip", url: genericZipURL),
                ReleaseAsset(name: "SHA256SUMS.txt", url: sumsURL),
            ]
        )
        let fallbackRes = UpdateInstaller.selectAssets(from: fallbackRelease)
        #expect(fallbackRes == .success(UpdateAssets(
            appZip: ReleaseAsset(name: "Therma-0.2.0.zip", url: genericZipURL),
            checksums: ReleaseAsset(name: "SHA256SUMS.txt", url: sumsURL)
        )))
    }

    @Test func selectAssetsMissingOrUntrusted() {
        let missingZip = ReleaseInfo(
            tag: "v0.2.0",
            version: SemVer(0, 2, 0),
            pageURL: pageURL,
            assets: [ReleaseAsset(name: "SHA256SUMS.txt", url: sumsURL)]
        )
        if case .failure(.missingAsset) = UpdateInstaller.selectAssets(from: missingZip) {} else {
            Issue.record("expected missingAsset for zip")
        }

        let missingSums = ReleaseInfo(
            tag: "v0.2.0",
            version: SemVer(0, 2, 0),
            pageURL: pageURL,
            assets: [ReleaseAsset(name: "Therma-0.2.0-macos-arm64.zip", url: arm64ZipURL)]
        )
        if case .failure(.missingAsset) = UpdateInstaller.selectAssets(from: missingSums) {} else {
            Issue.record("expected missingAsset for SHA256SUMS.txt")
        }

        let untrusted = ReleaseInfo(
            tag: "v0.2.0",
            version: SemVer(0, 2, 0),
            pageURL: pageURL,
            assets: [
                ReleaseAsset(name: "Therma-0.2.0-macos-arm64.zip", url: URL(string: "https://evil.example/Therma.zip")!),
                ReleaseAsset(name: "SHA256SUMS.txt", url: sumsURL),
            ]
        )
        if case .failure(.missingAsset) = UpdateInstaller.selectAssets(from: untrusted) {} else {
            Issue.record("expected missingAsset for untrusted URL")
        }
    }

    // MARK: - parseChecksum

    @Test func parseChecksumFormats() {
        let hexLower = String(repeating: "a1b2c3d4", count: 8)
        let hexUpper = hexLower.uppercased()

        let standard = "\(hexLower)  Therma-0.2.0-macos-arm64.zip\n"
        #expect(UpdateInstaller.parseChecksum(named: "Therma-0.2.0-macos-arm64.zip", from: standard) == hexLower)

        let binaryStar = "\(hexUpper) *Therma-0.2.0-macos-arm64.zip\r\n"
        #expect(UpdateInstaller.parseChecksum(named: "Therma-0.2.0-macos-arm64.zip", from: binaryStar) == hexLower)

        let dotSlash = "\(hexLower)  ./Therma-0.2.0-macos-arm64.zip\n"
        #expect(UpdateInstaller.parseChecksum(named: "Therma-0.2.0-macos-arm64.zip", from: dotSlash) == hexLower)

        let subdir = "\(hexLower)  build/Therma-0.2.0-macos-arm64.zip\n"
        #expect(UpdateInstaller.parseChecksum(named: "Therma-0.2.0-macos-arm64.zip", from: subdir) == hexLower)

        #expect(UpdateInstaller.parseChecksum(named: "Other.zip", from: standard) == nil)
        #expect(UpdateInstaller.parseChecksum(named: "Therma-0.2.0-macos-arm64.zip", from: "deadbeef  Therma-0.2.0-macos-arm64.zip") == nil)
        let badHex = String(repeating: "z", count: 64)
        #expect(UpdateInstaller.parseChecksum(named: "Therma-0.2.0-macos-arm64.zip", from: "\(badHex)  Therma-0.2.0-macos-arm64.zip") == nil)
    }

    // MARK: - validateInstallTarget

    @Test func validateInstallTargetCases() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("therma-target-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let validApp = tempDir.appendingPathComponent("Therma.app", isDirectory: true)
        #expect(UpdateInstaller.validateInstallTarget(bundleURL: validApp) == .success(validApp.standardizedFileURL))

        let nonApp = tempDir.appendingPathComponent("ThermaApp")
        if case .failure(.cannotReplaceInPlace) = UpdateInstaller.validateInstallTarget(bundleURL: nonApp) {} else {
            Issue.record("expected non-.app rejection")
        }

        let translocated = URL(fileURLWithPath: "/private/var/folders/xx/yy/T/AppTranslocation/12345/d/Therma.app")
        if case .failure(.cannotReplaceInPlace(let msg)) = UpdateInstaller.validateInstallTarget(bundleURL: translocated) {
            #expect(msg.localizedCaseInsensitiveContains("translocated"))
        } else {
            Issue.record("expected AppTranslocation rejection")
        }

        let missingParent = URL(fileURLWithPath: "/nonexistent-therma-dir-\(UUID().uuidString)/Therma.app")
        if case .failure(.cannotReplaceInPlace) = UpdateInstaller.validateInstallTarget(bundleURL: missingParent) {} else {
            Issue.record("expected unwritable parent rejection")
        }
    }

    // MARK: - stageUpdate

    @Test func stageUpdateEndToEnd() throws {
        let zipData = try makeMiniAppZip()
        let digest = UpdateInstaller.sha256Hex(of: zipData)
        let sums = "\(digest)  Therma-0.2.0-macos-arm64.zip\n"

        let staged = try UpdateInstaller.stageUpdate(
            zipData: zipData,
            checksumsText: sums,
            zipFilename: "Therma-0.2.0-macos-arm64.zip"
        )
        defer { try? FileManager.default.removeItem(at: staged.stagingRoot) }

        #expect(staged.appURL.lastPathComponent == "Therma.app")
        #expect(FileManager.default.fileExists(atPath: staged.appURL.appendingPathComponent("Contents/MacOS/ThermaApp").path))
    }

    @Test func stageUpdateRejectsCorruptAndInvalidBundles() throws {
        let zipData = try makeMiniAppZip()
        let wrongSums = "\(String(repeating: "0", count: 64))  Therma-0.2.0-macos-arm64.zip\n"

        #expect(throws: UpdateInstallError.checksumMismatch) {
            _ = try UpdateInstaller.stageUpdate(
                zipData: zipData,
                checksumsText: wrongSums,
                zipFilename: "Therma-0.2.0-macos-arm64.zip"
            )
        }

        #expect(throws: UpdateInstallError.checksumEntryMissing("Therma-0.2.0-macos-arm64.zip")) {
            _ = try UpdateInstaller.stageUpdate(
                zipData: zipData,
                checksumsText: "\(String(repeating: "0", count: 64))  other.zip\n",
                zipFilename: "Therma-0.2.0-macos-arm64.zip"
            )
        }

        let wrongIDZip = try makeMiniAppZip(bundleID: "com.evil.therma")
        let wrongIDDigest = UpdateInstaller.sha256Hex(of: wrongIDZip)
        do {
            _ = try UpdateInstaller.stageUpdate(
                zipData: wrongIDZip,
                checksumsText: "\(wrongIDDigest)  Therma-0.2.0-macos-arm64.zip\n",
                zipFilename: "Therma-0.2.0-macos-arm64.zip"
            )
            Issue.record("expected invalidBundle for wrong CFBundleIdentifier")
        } catch let err as UpdateInstallError {
            guard case .invalidBundle = err else {
                Issue.record("unexpected error: \(err)")
                return
            }
        }

        let noExecZip = try makeMiniAppZip(includeExecutable: false)
        let noExecDigest = UpdateInstaller.sha256Hex(of: noExecZip)
        do {
            _ = try UpdateInstaller.stageUpdate(
                zipData: noExecZip,
                checksumsText: "\(noExecDigest)  Therma-0.2.0-macos-arm64.zip\n",
                zipFilename: "Therma-0.2.0-macos-arm64.zip"
            )
            Issue.record("expected invalidBundle for missing executable")
        } catch let err as UpdateInstallError {
            guard case .invalidBundle = err else {
                Issue.record("unexpected error: \(err)")
                return
            }
        }
    }

    // MARK: - downloadAndStage

    @Test func downloadAndStageWithMockTransport() async throws {
        let zipData = try makeMiniAppZip()
        let digest = UpdateInstaller.sha256Hex(of: zipData)
        let sumsData = Data("\(digest)  Therma-0.2.0-macos-arm64.zip\n".utf8)

        let release = ReleaseInfo(
            tag: "v0.2.0",
            version: SemVer(0, 2, 0),
            pageURL: pageURL,
            assets: [
                ReleaseAsset(name: "Therma-0.2.0-macos-arm64.zip", url: arm64ZipURL),
                ReleaseAsset(name: "SHA256SUMS.txt", url: sumsURL),
            ]
        )
        let transport = RoutingTransport(routes: [
            sumsURL: (sumsData, 200),
            arm64ZipURL: (zipData, 200),
        ])
        let recorder = PhaseRecorder()

        let staged = try await UpdateInstaller.downloadAndStage(
            release: release,
            transport: transport,
            onPhase: { recorder.record($0) }
        )
        defer { try? FileManager.default.removeItem(at: staged.stagingRoot) }

        #expect(recorder.values == [.downloading, .verifying, .extracting])
        #expect(FileManager.default.fileExists(atPath: staged.appURL.path))
    }

    @Test func downloadAndStageHandlesHTTPError() async {
        let release = ReleaseInfo(
            tag: "v0.2.0",
            version: SemVer(0, 2, 0),
            pageURL: pageURL,
            assets: [
                ReleaseAsset(name: "Therma-0.2.0-macos-arm64.zip", url: arm64ZipURL),
                ReleaseAsset(name: "SHA256SUMS.txt", url: sumsURL),
            ]
        )
        let transport = RoutingTransport(routes: [
            sumsURL: (Data(), 503),
        ])

        do {
            _ = try await UpdateInstaller.downloadAndStage(release: release, transport: transport)
            Issue.record("expected downloadFailed")
        } catch let err as UpdateInstallError {
            guard case .downloadFailed(let msg) = err else {
                Issue.record("unexpected error: \(err)")
                return
            }
            #expect(msg.contains("503"))
        } catch {
            Issue.record("unexpected error type: \(error)")
        }
    }
}
