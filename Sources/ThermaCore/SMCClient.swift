import CThermaIO
import Foundation
import IOKit

public enum SMCError: Error, CustomStringConvertible, Sendable {
    case serviceNotFound
    case openFailed(kern_return_t)
    case callFailed(key: String, kernReturn: kern_return_t)
    case smcResultError(key: String, result: UInt8)
    case invalidKey(String)

    public var description: String {
        switch self {
        case .serviceNotFound:
            return "AppleSMC IOKit service not found"
        case .openFailed(let kr):
            return "IOServiceOpen(AppleSMC) failed: 0x\(String(kr, radix: 16))"
        case .callFailed(let key, let kr):
            return "SMC call failed for key '\(key)': 0x\(String(kr, radix: 16))"
        case .smcResultError(let key, let result):
            return "SMC returned non-zero result \(result) for key '\(key)'"
        case .invalidKey(let key):
            return "Invalid 4-char SMC key: '\(key)'"
        }
    }
}

public struct SMCKeyReading: Sendable {
    public let key: String
    public let dataType: String
    public let dataSize: UInt32
    public let rawBytes: [UInt8]
    public let doubleValue: Double?
    public let intValue: Int?

    public init(key: String, dataType: String, dataSize: UInt32, rawBytes: [UInt8], doubleValue: Double?, intValue: Int?) {
        self.key = key; self.dataType = dataType; self.dataSize = dataSize
        self.rawBytes = rawBytes; self.doubleValue = doubleValue; self.intValue = intValue
    }

    public var hexString: String {
        rawBytes.map { String(format: "%02x", $0) }.joined(separator: " ")
    }
}

public struct FanReading: Sendable {
    public let index: Int
    public let actualRPM: SMCKeyReading?
    public let minRPM: SMCKeyReading?
    public let maxRPM: SMCKeyReading?
    public let targetRPM: SMCKeyReading?
    public let mode: SMCKeyReading?
}

public struct FanReport: Sendable {
    public let fanCountKey: SMCKeyReading?
    public let fanCount: Int
    public let fans: [FanReading]
    public let ftstKey: SMCKeyReading?
}

/// Strictly read-only IOKit client for AppleSMC.
public final class SMCClient {
    private var connection: io_connect_t = IO_OBJECT_NULL

    public init() throws {
        let matching = IOServiceMatching("AppleSMC")
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != IO_OBJECT_NULL else {
            throw SMCError.serviceNotFound
        }
        defer { IOObjectRelease(service) }

        var conn: io_connect_t = IO_OBJECT_NULL
        let kr = IOServiceOpen(service, mach_task_self_, 0, &conn)
        guard kr == KERN_SUCCESS else {
            throw SMCError.openFailed(kr)
        }
        self.connection = conn
    }

    deinit {
        if connection != IO_OBJECT_NULL {
            IOServiceClose(connection)
            connection = IO_OBJECT_NULL
        }
    }

    public func readKey(_ key: String) throws -> SMCKeyReading {
        guard let fourCC = Self.stringToFourCC(key) else {
            throw SMCError.invalidKey(key)
        }

        // 1. Query key info (dataSize, dataType)
        var infoIn = ThermaSMCKeyData()
        infoIn.key = fourCC
        infoIn.data8 = UInt8(THERMA_SMC_CMD_GET_KEY_INFO)

        let infoOut = try callSMC(input: infoIn, label: key)
        if infoOut.result != 0 {
            throw SMCError.smcResultError(key: key, result: infoOut.result)
        }

        let dataSize = infoOut.keyInfo.dataSize
        let dataType = Self.fourCCToString(infoOut.keyInfo.dataType)

        // 2. Read key bytes
        var readIn = ThermaSMCKeyData()
        readIn.key = fourCC
        readIn.keyInfo.dataSize = dataSize
        readIn.data8 = UInt8(THERMA_SMC_CMD_READ_KEY)

        let readOut = try callSMC(input: readIn, label: key)
        if readOut.result != 0 {
            throw SMCError.smcResultError(key: key, result: readOut.result)
        }

        let clampedSize = min(Int(dataSize), 32)
        let bytes: [UInt8] = withUnsafeBytes(of: readOut.bytes) { raw in
            Array(raw.prefix(clampedSize))
        }

        let (doubleVal, intVal) = Self.decodeValue(dataType: dataType, bytes: bytes)

        return SMCKeyReading(
            key: key,
            dataType: dataType,
            dataSize: dataSize,
            rawBytes: bytes,
            doubleValue: doubleVal,
            intValue: intVal
        )
    }

    public func readTotalKeyCount() throws -> Int {
        let reading = try readKey("#KEY")
        return reading.intValue ?? 0
    }

    public func keyName(at index: UInt32) throws -> String {
        var input = ThermaSMCKeyData()
        input.data8 = UInt8(THERMA_SMC_CMD_GET_KEY_FROM_INDEX)
        input.data32 = index
        let output = try callSMC(input: input, label: "#\(index)")
        if output.result != 0 {
            throw SMCError.smcResultError(key: "#\(index)", result: output.result)
        }
        return Self.fourCCToString(output.key)
    }

    public func enumerateAllKeyNames() throws -> [String] {
        let total = try readTotalKeyCount()
        var keys: [String] = []
        keys.reserveCapacity(total)
        for i in 0..<UInt32(total) {
            if let name = try? keyName(at: i) {
                keys.append(name)
            }
        }
        return keys
    }

    public func readFanReport() -> FanReport {
        let fnum = try? readKey("FNum")
        let count = fnum?.intValue ?? 0
        var fans: [FanReading] = []
        for i in 0..<count {
            let reading = FanReading(
                index: i,
                actualRPM: try? readKey("F\(i)Ac"),
                minRPM: try? readKey("F\(i)Mn"),
                maxRPM: try? readKey("F\(i)Mx"),
                targetRPM: try? readKey("F\(i)Tg"),
                mode: try? readKey("F\(i)Md")
            )
            fans.append(reading)
        }
        let ftst = try? readKey("Ftst")
        return FanReport(fanCountKey: fnum, fanCount: count, fans: fans, ftstKey: ftst)
    }

    /// Scans all SMC keys starting with "T" and returns float/fixed-point readings within [15, 120] °C.
    public func scanTemperatureSensors() throws -> [SMCKeyReading] {
        let allKeys = try enumerateAllKeyNames()
        var results: [SMCKeyReading] = []
        for key in allKeys where key.hasPrefix("T") {
            guard let reading = try? readKey(key) else { continue }
            guard reading.dataType == "flt " || reading.dataType == "sp78" else { continue }
            guard let temp = reading.doubleValue, temp.isFinite, temp >= 15.0, temp <= 120.0 else {
                continue
            }
            results.append(reading)
        }
        return results.sorted { $0.key < $1.key }
    }

    private func callSMC(input: ThermaSMCKeyData, label: String) throws -> ThermaSMCKeyData {
        var inputCopy = input
        var output = ThermaSMCKeyData()
        var outputSize = MemoryLayout<ThermaSMCKeyData>.stride

        let kr = IOConnectCallStructMethod(
            connection,
            UInt32(THERMA_SMC_KERNEL_INDEX),
            &inputCopy,
            MemoryLayout<ThermaSMCKeyData>.stride,
            &output,
            &outputSize
        )
        guard kr == KERN_SUCCESS else {
            throw SMCError.callFailed(key: label, kernReturn: kr)
        }
        return output
    }

    public static func stringToFourCC(_ string: String) -> UInt32? {
        let utf8 = Array(string.utf8)
        guard utf8.count == 4 else { return nil }
        return (UInt32(utf8[0]) << 24)
            | (UInt32(utf8[1]) << 16)
            | (UInt32(utf8[2]) << 8)
            | UInt32(utf8[3])
    }

    public static func fourCCToString(_ code: UInt32) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF),
        ]
        return String(decoding: bytes, as: UTF8.self)
    }

    public static func decodeValue(dataType: String, bytes: [UInt8]) -> (Double?, Int?) {
        switch dataType {
        case "flt ":
            guard bytes.count >= 4 else { return (nil, nil) }
            let bits = UInt32(bytes[0])
                | (UInt32(bytes[1]) << 8)
                | (UInt32(bytes[2]) << 16)
                | (UInt32(bytes[3]) << 24)
            let value = Double(Float(bitPattern: bits))
            let intVal: Int? = value.isFinite ? Int(exactly: value.rounded()) : nil
            return (value, intVal)

        case "ui8 ", "flag":
            guard bytes.count >= 1 else { return (nil, nil) }
            let v = Int(bytes[0])
            return (Double(v), v)

        case "ui16":
            guard bytes.count >= 2 else { return (nil, nil) }
            let raw = (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
            return (Double(raw), Int(raw))

        case "ui32":
            guard bytes.count >= 4 else { return (nil, nil) }
            let raw = (UInt32(bytes[0]) << 24)
                | (UInt32(bytes[1]) << 16)
                | (UInt32(bytes[2]) << 8)
                | UInt32(bytes[3])
            return (Double(raw), Int(raw))

        case "si8 ":
            guard bytes.count >= 1 else { return (nil, nil) }
            let v = Int(Int8(bitPattern: bytes[0]))
            return (Double(v), v)

        case "si16":
            guard bytes.count >= 2 else { return (nil, nil) }
            let raw = Int16(bitPattern: (UInt16(bytes[0]) << 8) | UInt16(bytes[1]))
            return (Double(raw), Int(raw))

        case "fpe2":
            guard bytes.count >= 2 else { return (nil, nil) }
            let raw = (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
            let val = Double(raw) / 4.0
            return (val, Int(val.rounded()))

        case "sp78":
            guard bytes.count >= 2 else { return (nil, nil) }
            let raw = Int16(bitPattern: (UInt16(bytes[0]) << 8) | UInt16(bytes[1]))
            let val = Double(raw) / 256.0
            return (val, Int(val.rounded()))

        default:
            return (nil, nil)
        }
    }
}
