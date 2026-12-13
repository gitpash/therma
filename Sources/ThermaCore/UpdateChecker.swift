import Foundation

public struct SemVer: Equatable, Comparable, Sendable, CustomStringConvertible {
    public let major: Int, minor: Int, patch: Int
    /// Dot-separated pre-release identifiers (empty = a final release).
    public let prerelease: [String]

    public init(_ major: Int, _ minor: Int, _ patch: Int, prerelease: [String] = []) {
        self.major = major; self.minor = minor; self.patch = patch; self.prerelease = prerelease
    }

    /// Accepts `v1.2.3`, `1.2.3-rc.1`, `1.2` and `git describe` output like `v0.1.0-5-gabc123(-dirty)`
    /// (commits after a tag are build metadata, not a pre-release). Returns nil for anything else (`dev`, a bare hash).
    public init?(_ text: String) {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("v") || t.hasPrefix("V") { t.removeFirst() }
        if let plus = t.firstIndex(of: "+") { t = String(t[..<plus]) }
        var core = t
        var pre: String?
        if let dash = t.firstIndex(of: "-") {
            core = String(t[..<dash])
            pre = String(t[t.index(after: dash)...])
        }
        let nums = core.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard (2...3).contains(nums.count), nums.allSatisfy({ $0 != nil && $0! >= 0 }) else { return nil }
        major = nums[0]!; minor = nums[1]!; patch = nums.count > 2 ? nums[2]! : 0
        if let pre, !pre.isEmpty, !SemVer.isDescribeSuffix(pre) {
            prerelease = pre.split(separator: ".").map(String.init)
        } else {
            prerelease = []
        }
    }

    private static func isDescribeSuffix(_ s: String) -> Bool {
        // "5-gabc123" or "5-gabc123-dirty"
        let parts = s.split(separator: "-")
        guard parts.count >= 2, Int(parts[0]) != nil, parts[1].hasPrefix("g") else { return false }
        return true
    }

    public var description: String {
        "\(major).\(minor).\(patch)" + (prerelease.isEmpty ? "" : "-" + prerelease.joined(separator: "."))
    }

    public static func < (a: SemVer, b: SemVer) -> Bool {
        if (a.major, a.minor, a.patch) != (b.major, b.minor, b.patch) {
            return (a.major, a.minor, a.patch) < (b.major, b.minor, b.patch)
        }
        if a.prerelease.isEmpty { return false }       // final >= anything with same core
        if b.prerelease.isEmpty { return true }        // pre-release < final
        for (x, y) in zip(a.prerelease, b.prerelease) where x != y {
            switch (Int(x), Int(y)) {
            case let (i?, j?): return i < j
            case (_?, nil): return true
            case (nil, _?): return false
            default: return x < y
            }
        }
        return a.prerelease.count < b.prerelease.count
    }
}

public struct ReleaseAsset: Equatable, Sendable {
    public let name: String
    public let url: URL
}

public struct ReleaseInfo: Equatable, Sendable {
    public let tag: String
    public let version: SemVer
    public let pageURL: URL
    public let assets: [ReleaseAsset]
}

public enum UpdateCheckResult: Equatable, Sendable {
    case upToDate
    case available(ReleaseInfo)
    case skipped(String)      // disabled, rate-limited, or current version not comparable
    case failed(String)
}

public protocol UpdateTransport: Sendable {
    func fetch(_ request: URLRequest) async throws -> (Data, Int)
}

public struct URLSessionUpdateTransport: UpdateTransport {
    public init() {}
    public func fetch(_ request: URLRequest) async throws -> (Data, Int) {
        let (d, r) = try await URLSession.shared.data(for: request)
        return (d, (r as? HTTPURLResponse)?.statusCode ?? 0)
    }
}

/// Notify-only update check against the GitHub Releases API. Never downloads anything.
public final class UpdateChecker: @unchecked Sendable {
    public static let endpoint = URL(string: "https://api.github.com/repos/gitpash/therma/releases/latest")!
    public static let enabledKey = "therma.updateCheck.enabled"
    static let lastSuccessKey = "therma.updateCheck.lastSuccess"
    static let lastAttemptKey = "therma.updateCheck.lastAttempt"

    private let currentVersion: String
    private let transport: UpdateTransport
    private let defaults: UserDefaults
    private let now: @Sendable () -> Date
    public let minInterval: TimeInterval
    public let failureRetryInterval: TimeInterval

    public init(
        currentVersion: String = ThermaVersion.current,
        transport: UpdateTransport = URLSessionUpdateTransport(),
        defaults: UserDefaults = .standard,
        minInterval: TimeInterval = 24 * 3600,
        failureRetryInterval: TimeInterval = 3600,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.currentVersion = currentVersion; self.transport = transport; self.defaults = defaults
        self.minInterval = minInterval; self.failureRetryInterval = failureRetryInterval; self.now = now
    }

    /// Opt-out toggle, persisted. Default: on.
    public var isEnabled: Bool {
        get { defaults.object(forKey: Self.enabledKey) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Self.enabledKey) }
    }

    public static func parse(_ data: Data) -> ReleaseInfo? {
        struct Payload: Decodable {
            struct Asset: Decodable { let name: String; let browser_download_url: String }
            let tag_name: String
            let html_url: String
            let draft: Bool?
            let prerelease: Bool?
            let assets: [Asset]?
        }
        guard let p = try? JSONDecoder().decode(Payload.self, from: data),
            p.draft != true, let v = SemVer(p.tag_name),
            let page = safeGitHubURL(p.html_url)
        else { return nil }
        let assets = (p.assets ?? []).compactMap { a -> ReleaseAsset? in
            safeGitHubURL(a.browser_download_url).map { ReleaseAsset(name: a.name, url: $0) }
        }
        return ReleaseInfo(tag: p.tag_name, version: v, pageURL: page, assets: assets)
    }

    /// Only https URLs on github.com hosts are ever surfaced to the UI.
    static func safeGitHubURL(_ s: String) -> URL? {
        guard let u = URL(string: s), u.scheme == "https", let h = u.host?.lowercased(),
            h == "github.com" || h.hasSuffix(".github.com") || h.hasSuffix(".githubusercontent.com")
        else { return nil }
        return u
    }

    public func checkIfDue(force: Bool = false) async -> UpdateCheckResult {
        guard isEnabled || force else { return .skipped("update checks disabled") }
        guard let current = SemVer(currentVersion) else { return .skipped("development build") }
        let t = now().timeIntervalSince1970
        if !force {
            if let last = defaults.object(forKey: Self.lastSuccessKey) as? Double, t - last < minInterval {
                return .skipped("checked recently")
            }
            if let attempt = defaults.object(forKey: Self.lastAttemptKey) as? Double, t - attempt < failureRetryInterval {
                return .skipped("retrying later")
            }
        }
        defaults.set(t, forKey: Self.lastAttemptKey)
        var req = URLRequest(url: Self.endpoint, timeoutInterval: 10)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("Therma/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        do {
            let (data, status) = try await transport.fetch(req)
            guard status == 200 else { return .failed("HTTP \(status)") }
            guard let release = Self.parse(data) else { return .failed("unrecognised release payload") }
            defaults.set(t, forKey: Self.lastSuccessKey)
            return release.version > current ? .available(release) : .upToDate
        } catch {
            return .failed("\(error)")
        }
    }
}
