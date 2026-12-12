import CThermaIO
import Foundation
import IOKit

// MARK: - Errors

public enum SMCWriteError: Error, CustomStringConvertible, Equatable, Sendable {
    case keyNotAllowed(String)
    case badPayload(key: String, reason: String)
    case noFans
    case fanIndexOutOfRange(Int)
    case limitsUnavailable(fan: Int)
    case hardware(String)

    public var description: String {
        switch self {
        case .keyNotAllowed(let k): return "SMC key '\(k)' is not on the write whitelist"
        case .badPayload(let k, let r): return "bad payload for '\(k)': \(r)"
        case .noFans: return "no fans reported by SMC"
        case .fanIndexOutOfRange(let i): return "fan index \(i) out of range"
        case .limitsUnavailable(let i): return "fan \(i) min/max RPM unavailable"
        case .hardware(let m): return "SMC write failed: \(m)"
        }
    }
}

// MARK: - Whitelist / payload validation (pure)

/// The ONLY keys Therma may ever write: `F{i}Md` (ui8 mode, 0/1) and `F{i}Tg` (flt target RPM).
public enum SMCWriteGuard {
    public static let maxFanIndex = 7
    public static let absoluteMaxRPM: Double = 20_000

    public enum Kind: Equatable, Sendable {
        case mode(fan: Int)
        case target(fan: Int)
    }

    public static func classify(_ key: String) -> Kind? {
        let c = Array(key.utf8)
        guard c.count == 4, c[0] == UInt8(ascii: "F"),
            c[1] >= UInt8(ascii: "0"), c[1] <= UInt8(ascii: "0") + UInt8(maxFanIndex)
        else { return nil }
        let fan = Int(c[1] - UInt8(ascii: "0"))
        switch (c[2], c[3]) {
        case (UInt8(ascii: "M"), UInt8(ascii: "d")): return .mode(fan: fan)
        case (UInt8(ascii: "T"), UInt8(ascii: "g")): return .target(fan: fan)
        default: return nil
        }
    }

    public static func isAllowed(_ key: String) -> Bool { classify(key) != nil }

    public static func modeKey(_ fan: Int) -> String { "F\(fan)Md" }
    public static func targetKey(_ fan: Int) -> String { "F\(fan)Tg" }

    public static func modeBytes(forced: Bool) -> [UInt8] { [forced ? 1 : 0] }

    /// Little-endian IEEE-754 float, as AppleSMC `flt ` stores it on Apple Silicon.
    public static func targetBytes(rpm: Double) -> [UInt8] {
        let bits = Float(rpm).bitPattern
        return [UInt8(bits & 0xFF), UInt8((bits >> 8) & 0xFF), UInt8((bits >> 16) & 0xFF), UInt8((bits >> 24) & 0xFF)]
    }

    public static func decodeTarget(_ bytes: [UInt8]) -> Double? {
        guard bytes.count == 4 else { return nil }
        let bits = UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
        let v = Double(Float(bitPattern: bits))
        return v.isFinite ? v : nil
    }

    /// Throws unless (key, bytes) is an allowed write.
    public static func validate(key: String, bytes: [UInt8]) throws {
        guard let kind = classify(key) else { throw SMCWriteError.keyNotAllowed(key) }
        switch kind {
        case .mode:
            guard bytes.count == 1, bytes[0] == 0 || bytes[0] == 1 else {
                throw SMCWriteError.badPayload(key: key, reason: "mode must be one byte 0 or 1")
            }
        case .target:
            guard let v = decodeTarget(bytes), v >= 0, v <= absoluteMaxRPM else {
                throw SMCWriteError.badPayload(key: key, reason: "target must be a finite float in 0...\(Int(absoluteMaxRPM))")
            }
        }
    }
}

// MARK: - Protocol

/// Low-level SMC access used by the root helper. Writes are isolated here, away from `SMCClient`.
public protocol SMCWriter: AnyObject, Sendable {
    /// Numeric read of any key (read-only, e.g. FNum, F0Mn, F0Mx, F0Tg, F0Md).
    func readNumber(_ key: String) throws -> Double
    /// Raw write. Implementations MUST re-validate via `SMCWriteGuard.validate`.
    func writeKey(_ key: String, bytes: [UInt8]) throws
}

/// Fan-level facade that enforces whitelist, mode 0/1 and RPM clamping to the SMC-reported [Mn, Mx].
public struct GuardedSMCWriter: Sendable {
    public let inner: SMCWriter
    public init(_ inner: SMCWriter) { self.inner = inner }

    public func fanCount() throws -> Int {
        let raw = try inner.readNumber("FNum")
        guard raw.isFinite, let n = Int(exactly: raw.rounded()), n > 0 else { throw SMCWriteError.noFans }
        return min(n, SMCWriteGuard.maxFanIndex + 1)
    }

    public func limits(fan: Int) throws -> (min: Double, max: Double) {
        guard fan >= 0, fan <= SMCWriteGuard.maxFanIndex else { throw SMCWriteError.fanIndexOutOfRange(fan) }
        guard let lo = try? inner.readNumber("F\(fan)Mn"), let hi = try? inner.readNumber("F\(fan)Mx"),
            lo.isFinite, hi.isFinite, lo > 0, hi >= lo
        else { throw SMCWriteError.limitsUnavailable(fan: fan) }
        return (lo, hi)
    }

    public func setMode(fan: Int, forced: Bool) throws {
        try inner.writeKey(SMCWriteGuard.modeKey(fan), bytes: SMCWriteGuard.modeBytes(forced: forced))
    }

    /// Returns the RPM actually written (after clamping).
    @discardableResult
    public func setTarget(fan: Int, rpm: Double) throws -> Double {
        guard rpm.isFinite else { throw SMCWriteError.badPayload(key: SMCWriteGuard.targetKey(fan), reason: "non-finite rpm") }
        let (lo, hi) = try limits(fan: fan)
        let clamped = Swift.min(hi, Swift.max(lo, rpm))
        try inner.writeKey(SMCWriteGuard.targetKey(fan), bytes: SMCWriteGuard.targetBytes(rpm: clamped))
        return clamped
    }
}

// MARK: - In-memory fake (tests, thermad --dry-run)

public final class InMemorySMCWriter: SMCWriter, @unchecked Sendable {
    public struct Write: Equatable, Sendable {
        public let key: String
        public let bytes: [UInt8]
    }
    private let lock = NSLock()
    private var values: [String: Double]
    private var _writes: [Write] = []
    private var _failWrites = false

    public init(fans: Int = 2, minRPM: Double = 2317, maxRPM: Double = 6800) {
        var v: [String: Double] = ["FNum": Double(fans)]
        for i in 0..<fans {
            v["F\(i)Mn"] = minRPM
            v["F\(i)Mx"] = maxRPM
            v["F\(i)Md"] = 0
            v["F\(i)Tg"] = minRPM
        }
        values = v
    }

    public var writes: [Write] { lock.lock(); defer { lock.unlock() }; return _writes }
    public func setFailing(_ f: Bool) { lock.lock(); _failWrites = f; lock.unlock() }
    public func clearWrites() { lock.lock(); _writes.removeAll(); lock.unlock() }
    public func value(_ key: String) -> Double? { lock.lock(); defer { lock.unlock() }; return values[key] }
    public func setValue(_ key: String, _ v: Double) { lock.lock(); values[key] = v; lock.unlock() }

    public func readNumber(_ key: String) throws -> Double {
        lock.lock(); defer { lock.unlock() }
        guard let v = values[key] else { throw SMCError.invalidKey(key) }
        return v
    }

    public func writeKey(_ key: String, bytes: [UInt8]) throws {
        try SMCWriteGuard.validate(key: key, bytes: bytes)
        lock.lock(); defer { lock.unlock() }
        if _failWrites { throw SMCWriteError.hardware("simulated failure") }
        _writes.append(Write(key: key, bytes: bytes))
        switch SMCWriteGuard.classify(key)! {
        case .mode: values[key] = Double(bytes[0])
        case .target: values[key] = SMCWriteGuard.decodeTarget(bytes)
        }
    }
}

// MARK: - Real implementation (needs root to write)

public final class RealSMCWriter: SMCWriter, @unchecked Sendable {
    private let lock = NSLock()
    private let reader: SMCClient
    private var connection: io_connect_t = IO_OBJECT_NULL

    public init() throws {
        reader = try SMCClient()
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != IO_OBJECT_NULL else { throw SMCError.serviceNotFound }
        defer { IOObjectRelease(service) }
        var conn: io_connect_t = IO_OBJECT_NULL
        let kr = IOServiceOpen(service, mach_task_self_, 0, &conn)
        guard kr == KERN_SUCCESS else { throw SMCError.openFailed(kr) }
        connection = conn
    }

    deinit { if connection != IO_OBJECT_NULL { IOServiceClose(connection) } }

    public func readNumber(_ key: String) throws -> Double {
        lock.lock(); defer { lock.unlock() }
        let r = try reader.readKey(key)
        guard let v = r.doubleValue else { throw SMCError.invalidKey(key) }
        return v
    }

    public func writeKey(_ key: String, bytes: [UInt8]) throws {
        try SMCWriteGuard.validate(key: key, bytes: bytes)  // defense in depth
        lock.lock(); defer { lock.unlock() }

        // Verify size and type against the live SMC before touching anything.
        let info = try reader.readKey(key)
        let expectedType = SMCWriteGuard.classify(key).map { kind -> String in
            if case .mode = kind { return "ui8 " } else { return "flt " }
        }
        guard info.dataType == expectedType, Int(info.dataSize) == bytes.count else {
            throw SMCWriteError.badPayload(
                key: key, reason: "SMC reports \(info.dataType)/\(info.dataSize), refusing to write")
        }
        guard let fourCC = SMCClient.stringToFourCC(key) else { throw SMCError.invalidKey(key) }

        var input = ThermaSMCKeyData()
        input.key = fourCC
        input.keyInfo.dataSize = info.dataSize
        input.data8 = UInt8(THERMA_SMC_CMD_WRITE_KEY)
        withUnsafeMutableBytes(of: &input.bytes) { raw in
            for (i, b) in bytes.enumerated() { raw[i] = b }
        }
        var output = ThermaSMCKeyData()
        var outSize = MemoryLayout<ThermaSMCKeyData>.stride
        let kr = IOConnectCallStructMethod(
            connection, UInt32(THERMA_SMC_KERNEL_INDEX),
            &input, MemoryLayout<ThermaSMCKeyData>.stride, &output, &outSize)
        guard kr == KERN_SUCCESS else {
            throw SMCWriteError.hardware("IOConnectCallStructMethod 0x\(String(kr, radix: 16)) for \(key) (root required?)")
        }
        guard output.result == 0 else {
            throw SMCWriteError.hardware("SMC result \(output.result) for \(key)")
        }
    }
}
