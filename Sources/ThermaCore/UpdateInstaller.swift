import CryptoKit
import Foundation

public enum UpdateInstallError: Error, Equatable, LocalizedError, Sendable {
    case missingAsset(String)
    case checksumMismatch
    case checksumEntryMissing(String)
    case downloadFailed(String)
    case cannotReplaceInPlace(String)
    case extractionFailed(String)
    case invalidBundle(String)

    public var errorDescription: String? {
        switch self {
        case .missingAsset(let detail):
            return "Release is missing required asset (\(detail))."
        case .checksumMismatch:
            return "SHA-256 checksum verification failed."
        case .checksumEntryMissing(let name):
            return "SHA256SUMS.txt does not contain an entry for \(name)."
        case .downloadFailed(let reason):
            return "Download failed: \(reason)"
        case .cannotReplaceInPlace(let reason):
            return "Cannot update in place: \(reason)"
        case .extractionFailed(let reason):
            return "Failed to extract update archive: \(reason)"
        case .invalidBundle(let reason):
            return "Downloaded app bundle is invalid: \(reason)"
        }
    }
}

public struct UpdateAssets: Equatable, Sendable {
    public let appZip: ReleaseAsset
    public let checksums: ReleaseAsset

    public init(appZip: ReleaseAsset, checksums: ReleaseAsset) {
        self.appZip = appZip
        self.checksums = checksums
    }
}

public enum UpdateInstallPhase: Equatable, Sendable {
    case downloading
    case verifying
    case extracting
}

public struct StagedUpdate: Equatable, Sendable {
    public let appURL: URL
    public let stagingRoot: URL

    public init(appURL: URL, stagingRoot: URL) {
        self.appURL = appURL
        self.stagingRoot = stagingRoot
    }
}

public enum UpdateInstaller {
    /// Selects the macOS app archive and `SHA256SUMS.txt` from a release and re-verifies both URLs.
    public static func selectAssets(from release: ReleaseInfo) -> Result<UpdateAssets, UpdateInstallError> {
        let appZip = release.assets.first {
            $0.name.hasPrefix("Therma-") && $0.name.hasSuffix("-macos-arm64.zip")
        } ?? release.assets.first {
            $0.name.hasPrefix("Therma-") && $0.name.hasSuffix(".zip")
        }
        guard let zip = appZip else {
            return .failure(.missingAsset("Therma-*.zip"))
        }
        guard let sums = release.assets.first(where: { $0.name == "SHA256SUMS.txt" }) else {
            return .failure(.missingAsset("SHA256SUMS.txt"))
        }
        guard UpdateChecker.safeGitHubURL(zip.url.absoluteString) != nil else {
            return .failure(.missingAsset("untrusted URL for \(zip.name)"))
        }
        guard UpdateChecker.safeGitHubURL(sums.url.absoluteString) != nil else {
            return .failure(.missingAsset("untrusted URL for \(sums.name)"))
        }
        return .success(UpdateAssets(appZip: zip, checksums: sums))
    }

    /// Parses standard `shasum -a 256` output (`<64-hex>  <path>` or `<64-hex> *<path>`).
    /// Matches exact filename or basename and normalizes hex to lowercase.
    public static func parseChecksum(named filename: String, from sumsText: String) -> String? {
        let target = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return nil }

        for rawLine in sumsText.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            guard let wsIndex = line.firstIndex(where: { $0 == " " || $0 == "\t" }) else { continue }
            let hashPart = String(line[..<wsIndex])
            guard hashPart.count == 64, hashPart.allSatisfy(\.isHexDigit) else { continue }

            var pathPart = line[wsIndex...].trimmingCharacters(in: .whitespaces)
            if pathPart.hasPrefix("*") {
                pathPart.removeFirst()
            }
            while pathPart.hasPrefix("./") {
                pathPart.removeFirst(2)
            }
            guard !pathPart.isEmpty else { continue }

            let baseName = URL(fileURLWithPath: pathPart).lastPathComponent
            if pathPart == target || baseName == target {
                return hashPart.lowercased()
            }
        }
        return nil
    }

    /// Computes lowercase hex SHA-256 digest of `data`.
    public static func sha256Hex(of data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Validates that `bundleURL` is a replaceable `.app` bundle in a writable directory and not translocated.
    public static func validateInstallTarget(
        bundleURL: URL,
        fileManager: FileManager = .default
    ) -> Result<URL, UpdateInstallError> {
        let standardized = bundleURL.standardizedFileURL
        guard standardized.pathExtension == "app" else {
            return .failure(.cannotReplaceInPlace("not running from an .app bundle"))
        }
        if standardized.path.contains("/AppTranslocation/") {
            return .failure(.cannotReplaceInPlace("app is translocated — move Therma.app to /Applications first"))
        }
        let parentDir = standardized.deletingLastPathComponent()
        guard fileManager.isWritableFile(atPath: parentDir.path) else {
            return .failure(.cannotReplaceInPlace("install folder is not writable"))
        }
        return .success(standardized)
    }

    /// Verifies SHA-256, extracts the zip with `/usr/bin/ditto`, and validates the resulting `Therma.app` bundle.
    public static func stageUpdate(
        zipData: Data,
        checksumsText: String,
        zipFilename: String,
        expectedBundleID: String = ThermaIdentifiers.appBundleID,
        tempRoot: URL? = nil
    ) throws -> StagedUpdate {
        try stageUpdateInternal(
            zipData: zipData,
            checksumsText: checksumsText,
            zipFilename: zipFilename,
            expectedBundleID: expectedBundleID,
            tempRoot: tempRoot,
            onPhase: { _ in }
        )
    }

    private static func stageUpdateInternal(
        zipData: Data,
        checksumsText: String,
        zipFilename: String,
        expectedBundleID: String,
        tempRoot: URL?,
        onPhase: (UpdateInstallPhase) -> Void
    ) throws -> StagedUpdate {
        onPhase(.verifying)
        guard let expectedHash = parseChecksum(named: zipFilename, from: checksumsText) else {
            throw UpdateInstallError.checksumEntryMissing(zipFilename)
        }
        let actualHash = sha256Hex(of: zipData)
        guard actualHash == expectedHash else {
            throw UpdateInstallError.checksumMismatch
        }

        onPhase(.extracting)
        let fm = FileManager.default
        let baseTemp = tempRoot ?? fm.temporaryDirectory
        let stagingRoot = baseTemp.appendingPathComponent("therma-update-\(UUID().uuidString)", isDirectory: true)
        let extractDir = stagingRoot.appendingPathComponent("extracted", isDirectory: true)
        let zipURL = stagingRoot.appendingPathComponent("update.zip")

        do {
            try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
            try zipData.write(to: zipURL, options: .atomic)
        } catch {
            try? fm.removeItem(at: stagingRoot)
            throw UpdateInstallError.extractionFailed(error.localizedDescription)
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = ["-xk", zipURL.path, extractDir.path]
        let errPipe = Pipe()
        proc.standardError = errPipe
        proc.standardOutput = FileHandle.nullDevice

        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            try? fm.removeItem(at: stagingRoot)
            throw UpdateInstallError.extractionFailed(error.localizedDescription)
        }

        guard proc.terminationStatus == 0 else {
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            let errText = String(data: errData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            try? fm.removeItem(at: stagingRoot)
            throw UpdateInstallError.extractionFailed(
                (errText?.isEmpty == false ? errText! : "ditto exited with status \(proc.terminationStatus)")
            )
        }

        let appURL: URL
        let directApp = extractDir.appendingPathComponent("Therma.app", isDirectory: true)
        if fm.fileExists(atPath: directApp.path) {
            appURL = directApp
        } else if let children = try? fm.contentsOfDirectory(at: extractDir, includingPropertiesForKeys: nil),
                  let found = children.first(where: { $0.lastPathComponent == "Therma.app" }) {
            appURL = found
        } else {
            try? fm.removeItem(at: stagingRoot)
            throw UpdateInstallError.invalidBundle("Therma.app not found in archive")
        }

        let execURL = appURL.appendingPathComponent("Contents/MacOS/ThermaApp")
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: execURL.path, isDirectory: &isDir), !isDir.boolValue else {
            try? fm.removeItem(at: stagingRoot)
            throw UpdateInstallError.invalidBundle("missing Contents/MacOS/ThermaApp")
        }

        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let plistData = try? Data(contentsOf: plistURL),
              let plistObj = try? PropertyListSerialization.propertyList(from: plistData, format: nil),
              let plist = plistObj as? [String: Any],
              let bundleID = plist["CFBundleIdentifier"] as? String
        else {
            try? fm.removeItem(at: stagingRoot)
            throw UpdateInstallError.invalidBundle("unreadable Contents/Info.plist")
        }
        guard bundleID == expectedBundleID else {
            try? fm.removeItem(at: stagingRoot)
            throw UpdateInstallError.invalidBundle("unexpected CFBundleIdentifier (\(bundleID))")
        }

        return StagedUpdate(appURL: appURL, stagingRoot: stagingRoot)
    }

    /// Downloads `SHA256SUMS.txt` and the release archive, verifies SHA-256, and stages `Therma.app`.
    public static func downloadAndStage(
        release: ReleaseInfo,
        transport: UpdateTransport = URLSessionUpdateTransport(),
        onPhase: @escaping @Sendable (UpdateInstallPhase) -> Void = { _ in }
    ) async throws -> StagedUpdate {
        let assets: UpdateAssets
        switch selectAssets(from: release) {
        case .success(let a): assets = a
        case .failure(let err): throw err
        }

        onPhase(.downloading)

        var sumsReq = URLRequest(url: assets.checksums.url, timeoutInterval: 30)
        sumsReq.setValue("Therma/\(ThermaVersion.current)", forHTTPHeaderField: "User-Agent")
        let sumsData: Data
        let sumsStatus: Int
        do {
            (sumsData, sumsStatus) = try await transport.fetch(sumsReq)
        } catch {
            throw UpdateInstallError.downloadFailed(error.localizedDescription)
        }
        guard sumsStatus == 200 else {
            throw UpdateInstallError.downloadFailed("SHA256SUMS.txt HTTP \(sumsStatus)")
        }
        guard let sumsText = String(data: sumsData, encoding: .utf8) else {
            throw UpdateInstallError.downloadFailed("SHA256SUMS.txt is not valid UTF-8")
        }

        var zipReq = URLRequest(url: assets.appZip.url, timeoutInterval: 120)
        zipReq.setValue("Therma/\(ThermaVersion.current)", forHTTPHeaderField: "User-Agent")
        let zipData: Data
        let zipStatus: Int
        do {
            (zipData, zipStatus) = try await transport.fetch(zipReq)
        } catch {
            throw UpdateInstallError.downloadFailed(error.localizedDescription)
        }
        guard zipStatus == 200 else {
            throw UpdateInstallError.downloadFailed("\(assets.appZip.name) HTTP \(zipStatus)")
        }

        return try await Task.detached(priority: .userInitiated) {
            try stageUpdateInternal(
                zipData: zipData,
                checksumsText: sumsText,
                zipFilename: assets.appZip.name,
                expectedBundleID: ThermaIdentifiers.appBundleID,
                tempRoot: nil,
                onPhase: onPhase
            )
        }.value
    }

    /// Spawns a detached `/bin/sh` helper that waits for `currentPID` to exit, atomically swaps
    /// `destinationAppURL` with `staged.appURL` (with rollback on failure), clears quarantine, and relaunches.
    public static func launchReplacementScript(
        staged: StagedUpdate,
        destinationAppURL: URL,
        currentPID: Int32 = ProcessInfo.processInfo.processIdentifier
    ) throws {
        let script = #"""
            pid="$1"
            staged="$2"
            dest="$3"
            root="$4"
            backup="${dest}.therma-old"

            i=0
            while [ "$i" -lt 100 ]; do
                if ! kill -0 "$pid" 2>/dev/null; then
                    break
                fi
                sleep 0.1
                i=$((i + 1))
            done

            rm -rf "$backup"
            if mv "$dest" "$backup"; then
                if mv "$staged" "$dest"; then
                    rm -rf "$backup" "$root"
                    xattr -dr com.apple.quarantine "$dest" 2>/dev/null || true
                    open "$dest"
                    exit 0
                else
                    mv "$backup" "$dest" 2>/dev/null || true
                    exit 1
                fi
            fi
            exit 1
            """#

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = [
            "-c",
            script,
            "_",
            String(currentPID),
            staged.appURL.path,
            destinationAppURL.standardizedFileURL.path,
            staged.stagingRoot.path,
        ]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
    }
}
