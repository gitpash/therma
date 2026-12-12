import Testing

@testable import ThermaCore

@Suite struct GroupingTests {
    @Test func keyMapping() {
        #expect(SensorGrouping.group(forKey: "Tp0A") == .cpuP)
        #expect(SensorGrouping.group(forKey: "Te04") == .cpuE)
        #expect(SensorGrouping.group(forKey: "Tg0W") == .gpu)
        #expect(SensorGrouping.group(forKey: "TH0a") == .ssd)
        #expect(SensorGrouping.group(forKey: "TH0x") == nil)
        #expect(SensorGrouping.group(forKey: "TB1T") == .battery)
        #expect(SensorGrouping.group(forKey: "Ts1P") == .chassis)
        #expect(SensorGrouping.group(forKey: "Tf05") == nil)
    }

    @Test func filtersOutOfRangeAndComputesStats() {
        let g = SensorGrouping.groups(from: [
            ("Tp00", 50), ("Tp01", 70), ("Tp02", 10), ("Tp03", 130), ("Tf06", 85),
            ("Tp04", .nan),
        ])
        #expect(g.count == 1)
        #expect(g[0].group == .cpuP)
        #expect(g[0].count == 2)
        #expect(g[0].average == 60)
        #expect(g[0].maximum == 70)
    }

    @Test func formatting() {
        #expect(ThermaFormat.menuBarTitle(cpuMax: 62.2, avgRPM: 4396.8) == "62° 4397")
        #expect(ThermaFormat.menuBarTitle(cpuMax: nil, avgRPM: nil) == "—")
        #expect(ThermaFormat.fanFraction(actual: 4558, min: 2317, max: 6800) > 0.49)
        #expect(ThermaFormat.fanFraction(actual: 100, min: 2317, max: 6800) == 0)
        #expect(ThermaFormat.fanFraction(actual: 9000, min: 2317, max: 6800) == 1)
    }
}
