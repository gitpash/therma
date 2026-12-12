import CThermaIO
import Foundation
import IOKit

public struct BatteryInfo: Sendable {
    public let cycleCount: Int?
    public let designCapacity: Int?
    public let appleRawMaxCapacity: Int?
    public let maxCapacity: Int?
    public let currentCapacity: Int?
    public let appleRawCurrentCapacity: Int?
    public let temperatureCelsius: Double?
    public let isCharging: Bool?
    public let externalConnected: Bool?
    public let voltageMilliVolts: Int?
    public let amperageMilliAmps: Int?

    public var healthPercent: Double? {
        guard let design = designCapacity, design > 0, let rawMax = appleRawMaxCapacity else { return nil }
        return (Double(rawMax) / Double(design)) * 100.0
    }
}

public struct NVMeSMARTInfo: Sendable {
    public let serviceName: String
    public let modelNumber: String
    public let firmwareRevision: String
    public let smartReadable: Bool
    public let pluginReturn: IOReturn
    public let queryReturn: IOReturn
    public let smartReadReturn: IOReturn
    public let criticalWarning: UInt8
    public let temperatureCelsius: Int?
    public let availableSparePercent: UInt8
    public let availableSpareThresholdPercent: UInt8
    public let percentageUsed: UInt8
    public let dataUnitsRead: UInt64
    public let dataUnitsWritten: UInt64
    public let powerCycles: UInt64
    public let powerOnHours: UInt64
    public let unsafeShutdowns: UInt64
    public let mediaErrors: UInt64
    public let errorLogEntries: UInt64

    /// NVMe spec: 1 data unit = 1000 * 512 bytes = 512,000 bytes.
    public var terabytesRead: Double {
        Double(dataUnitsRead) * 512_000.0 / 1_000_000_000_000.0
    }

    public var terabytesWritten: Double {
        Double(dataUnitsWritten) * 512_000.0 / 1_000_000_000_000.0
    }
}

public enum SystemMaintenance {
    public static func hardwareModel() -> String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        guard size > 0 else { return "unknown" }
        var buffer = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.model", &buffer, &size, nil, 0)
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    public static func thermalStateName() -> String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    public static func readBatteryInfo() -> BatteryInfo? {
        let service = IOServiceGetMatchingService(
            kIOMainPortDefault,
            IOServiceMatching("AppleSmartBattery")
        )
        guard service != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(service) }

        var propsRef: Unmanaged<CFMutableDictionary>?
        let kr = IORegistryEntryCreateCFProperties(service, &propsRef, kCFAllocatorDefault, 0)
        guard kr == KERN_SUCCESS, let props = propsRef?.takeRetainedValue() as? [String: Any] else {
            return nil
        }

        // AppleSmartBattery Temperature is in centi-Kelvin (e.g., 3025 -> 30.25 °C? No: centi-Celsius on Apple Silicon, e.g., 2980 -> 29.80 °C; on some Intel it was deci-Kelvin).
        // Let's handle both cleanly: if > 20000 it's centi-Kelvin; if 1000..10000 it's centi-Celsius.
        let nested = props["BatteryData"] as? [String: Any] ?? [:]
        func intProp(_ k: String) -> Int? {
            (props[k] as? Int) ?? (nested[k] as? Int)
        }
        let tempCelsius: Double? = (intProp("Temperature") ?? intProp("VirtualTemperature")).map { raw in
            if raw > 20_000 {
                return (Double(raw) / 100.0) - 273.15
            } else {
                return Double(raw) / 100.0
            }
        }

        return BatteryInfo(
            cycleCount: props["CycleCount"] as? Int,
            designCapacity: intProp("DesignCapacity"),
            appleRawMaxCapacity: intProp("AppleRawMaxCapacity") ?? intProp("NominalChargeCapacity"),
            maxCapacity: props["MaxCapacity"] as? Int,
            currentCapacity: props["CurrentCapacity"] as? Int,
            appleRawCurrentCapacity: props["AppleRawCurrentCapacity"] as? Int,
            temperatureCelsius: tempCelsius,
            isCharging: props["IsCharging"] as? Bool,
            externalConnected: props["ExternalConnected"] as? Bool,
            voltageMilliVolts: props["Voltage"] as? Int,
            amperageMilliAmps: props["InstantAmperage"] as? Int ?? props["Amperage"] as? Int
        )
    }

    public static func readNVMeSMART() -> [NVMeSMARTInfo] {
        let maxEntries = 8
        var entries = [ThermaNVMeSMARTEntry](repeating: ThermaNVMeSMARTEntry(), count: maxEntries)
        let count = Int(therma_read_nvme_smart(&entries, Int32(maxEntries)))
        guard count > 0 else { return [] }

        return entries.prefix(count).map { e in
            let serviceName = withUnsafePointer(to: e.serviceName) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: e.serviceName)) {
                    String(cString: $0)
                }
            }
            let modelNumber = withUnsafePointer(to: e.modelNumber) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: e.modelNumber)) {
                    String(cString: $0)
                }
            }
            let firmwareRevision = withUnsafePointer(to: e.firmwareRevision) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: e.firmwareRevision)) {
                    String(cString: $0)
                }
            }
            let tempC: Int? = e.temperatureKelvin > 0 ? Int(e.temperatureKelvin) - 273 : nil

            return NVMeSMARTInfo(
                serviceName: serviceName,
                modelNumber: modelNumber,
                firmwareRevision: firmwareRevision,
                smartReadable: e.smartReadable,
                pluginReturn: e.pluginReturn,
                queryReturn: e.queryReturn,
                smartReadReturn: e.smartReadReturn,
                criticalWarning: e.criticalWarning,
                temperatureCelsius: tempC,
                availableSparePercent: e.availableSpare,
                availableSpareThresholdPercent: e.availableSpareThreshold,
                percentageUsed: e.percentageUsed,
                dataUnitsRead: e.dataUnitsReadLow,
                dataUnitsWritten: e.dataUnitsWrittenLow,
                powerCycles: e.powerCyclesLow,
                powerOnHours: e.powerOnHoursLow,
                unsafeShutdowns: e.unsafeShutdownsLow,
                mediaErrors: e.mediaErrorsLow,
                errorLogEntries: e.errorLogEntriesLow
            )
        }
    }
}
