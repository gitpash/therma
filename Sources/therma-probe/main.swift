import Foundation
import ThermaCore

func formatReading(_ r: SMCKeyReading?) -> String {
    guard let r else { return "unavailable" }
    let valStr: String
    if let d = r.doubleValue {
        if r.dataType == "ui8 " || r.dataType == "ui16" || r.dataType == "ui32" || r.dataType == "flag" {
            valStr = "\(r.intValue ?? Int(d))"
        } else {
            valStr = String(format: "%.2f", d)
        }
    } else {
        valStr = "n/a"
    }
    return "\(valStr)  [type='\(r.dataType)', size=\(r.dataSize), hex=\(r.hexString)]"
}

// Flags: --report [--json] [--out FILE]  sanitized compatibility report (Markdown + JSON), --version
let probeArgs = Array(CommandLine.arguments.dropFirst())
if probeArgs.contains("--version") {
    print("therma-probe \(ThermaVersion.current)")
    exit(0)
}
if probeArgs.contains("-h") || probeArgs.contains("--help") {
    print("""
        usage: therma-probe [--report [--json] [--out FILE]] [--version]
          (no flags)  full read-only dump of fan/sensor/battery/SMART keys (may include drive model and serial-like data)
          --report    sanitized compatibility report for GitHub issues: Markdown + JSON, no serials/hostnames/usernames
          --json      with --report: JSON only
          --out FILE  with --report: write to FILE instead of stdout
        """)
    exit(0)
}
if probeArgs.contains("--report") {
    var outPath: String?
    if let i = probeArgs.firstIndex(of: "--out") {
        guard i + 1 < probeArgs.count else {
            fputs("therma-probe: --out requires a file path\n", stderr)
            exit(64)
        }
        outPath = probeArgs[i + 1]
    }
    let smc: SMCClient
    do { smc = try SMCClient() } catch {
        fputs("therma-probe: cannot open AppleSMC: \(error)\n", stderr)
        exit(1)
    }
    let report = CompatibilityReportBuilder.build(source: smc, env: .current())
    let text = probeArgs.contains("--json") ? report.json() + "\n" : report.combined()
    if let outPath {
        do { try text.write(toFile: outPath, atomically: true, encoding: .utf8) } catch {
            fputs("therma-probe: cannot write \(outPath): \(error)\n", stderr)
            exit(1)
        }
        print("wrote \(outPath)")
    } else {
        print(text, terminator: "")
    }
    exit(0)
}

print("=== therma-probe (STRICTLY READ-ONLY) ===")
print("Model:         \(SystemMaintenance.hardwareModel())")
print("Thermal state: \(SystemMaintenance.thermalStateName())")
print("")

// 1. SMC
do {
    let smc = try SMCClient()
    let totalKeys = (try? smc.readTotalKeyCount()) ?? 0
    print("--- AppleSMC (total keys: \(totalKeys)) ---")

    let fanReport = smc.readFanReport()
    print("FNum: \(formatReading(fanReport.fanCountKey))")
    print("Ftst: \(formatReading(fanReport.ftstKey))")

    for fan in fanReport.fans {
        let i = fan.index
        print("Fan \(i):")
        print("  F\(i)Ac (actual RPM): \(formatReading(fan.actualRPM))")
        print("  F\(i)Mn (min RPM):    \(formatReading(fan.minRPM))")
        print("  F\(i)Mx (max RPM):    \(formatReading(fan.maxRPM))")
        print("  F\(i)Tg (target RPM): \(formatReading(fan.targetRPM))")
        print("  F\(i)Md (mode):       \(formatReading(fan.mode))")
    }

    print("")
    let temps = try smc.scanTemperatureSensors()
    print("--- SMC Temperature Sensors (15..120 °C, found \(temps.count)) ---")
    for t in temps {
        if let v = t.doubleValue {
            print(String(format: "  %-4s  %6.2f °C  [type='%@', size=%u]", (t.key as NSString).utf8String!, v, t.dataType, t.dataSize))
        }
    }
} catch {
    print("SMC Error: \(error)")
}

print("")

// 2. Battery
print("--- AppleSmartBattery ---")
if let bat = SystemMaintenance.readBatteryInfo() {
    print("  CycleCount:          \(bat.cycleCount.map(String.init) ?? "n/a")")
    print("  DesignCapacity:      \(bat.designCapacity.map { "\($0) mAh" } ?? "n/a")")
    print("  AppleRawMaxCapacity: \(bat.appleRawMaxCapacity.map { "\($0) mAh" } ?? "n/a")")
    print("  MaxCapacity:         \(bat.maxCapacity.map { "\($0)%" } ?? "n/a")")
    print("  CurrentCapacity:     \(bat.currentCapacity.map { "\($0)%" } ?? "n/a")")
    if let health = bat.healthPercent {
        print(String(format: "  Health (RawMax/Des): %.1f%%", health))
    }
    if let temp = bat.temperatureCelsius {
        print(String(format: "  Temperature:         %.2f °C", temp))
    }
    print("  IsCharging:          \(bat.isCharging.map(String.init) ?? "n/a")")
    print("  ExternalConnected:   \(bat.externalConnected.map(String.init) ?? "n/a")")
    if let v = bat.voltageMilliVolts, let a = bat.amperageMilliAmps {
        print("  Voltage / Amperage:  \(v) mV / \(a) mA")
    }
} else {
    print("  AppleSmartBattery unavailable")
}

print("")

// 3. NVMe SMART
print("--- NVMe SMART (non-root probe) ---")
let drives = SystemMaintenance.readNVMeSMART()
if drives.isEmpty {
    print("  No NVMe SMART capable services found")
} else {
    for (idx, d) in drives.enumerated() {
        print("Drive \(idx): service=\(d.serviceName)")
        print("  SMART readable without root: \(d.smartReadable)")
        if !d.smartReadable {
            print(String(format: "  IOReturns: plugin=0x%08x query=0x%08x smartRead=0x%08x",
                         UInt32(bitPattern: d.pluginReturn),
                         UInt32(bitPattern: d.queryReturn),
                         UInt32(bitPattern: d.smartReadReturn)))
        } else {
            if !d.modelNumber.isEmpty {
                print("  Model / FW:         \(d.modelNumber) / \(d.firmwareRevision)")
            }
            print("  Percentage Used:    \(d.percentageUsed)%")
            print("  Available Spare:    \(d.availableSparePercent)% (threshold \(d.availableSpareThresholdPercent)%)")
            if let temp = d.temperatureCelsius {
                print("  Temperature:        \(temp) °C")
            }
            print(String(format: "  Data Read:          %.2f TB (%llu units)", d.terabytesRead, d.dataUnitsRead))
            print(String(format: "  Data Written:       %.2f TB (%llu units)", d.terabytesWritten, d.dataUnitsWritten))
            print("  Power On Hours:     \(d.powerOnHours)")
            print("  Power Cycles:       \(d.powerCycles)")
            print("  Unsafe Shutdowns:   \(d.unsafeShutdowns)")
            print("  Media Errors:       \(d.mediaErrors) (error log entries: \(d.errorLogEntries))")
            print("  Critical Warning:   0x\(String(d.criticalWarning, radix: 16))")
        }
    }
}
