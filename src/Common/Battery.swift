import Foundation
import IOKit
import IOKit.ps

/// What macOS power management reports — cheap (one call to powerd), safe to read often.
struct BatterySnapshot: Equatable {
    var valid = false
    var percent = 0
    /// macOS currently powers the Mac from AC (false while the adapter is bypassed for a forced discharge).
    var acPowered = false
    var isCharging = false
    var isCharged = false
    var minutesToEmpty: Int?
    var minutesToFull: Int?
}

/// Detailed numbers from the AppleSmartBattery driver (only read while the panel is open,
/// or by the daemon right before sleep).
struct BatteryTelemetry: Equatable {
    var voltage_mV: Int?
    var amperage_mA: Int?            // > 0 charging, < 0 discharging
    var rawCurrent_mAh: Int?
    var rawMax_mAh: Int?
    var nominal_mAh: Int?
    var design_mAh: Int?
    var cycleCount: Int?
    var designCycleCount: Int?
    var temperatureC: Double?
    var systemLoad_mW: Int?          // what the Mac itself consumes right now
    var systemPowerIn_mW: Int?       // what is drawn from the power adapter
    var adapterWatts: Int?
    var adapterName: String?

    /// Same number macOS shows as "Maximum Capacity".
    var healthPercent: Int? {
        guard let design = design_mAh, design > 0, let full = nominal_mAh ?? rawMax_mAh else { return nil }
        return min(100, Int((Double(full) / Double(design) * 100).rounded()))
    }

    /// Signed battery power in watts (+ charging, − discharging).
    var batteryPowerW: Double? {
        guard let v = voltage_mV, let a = amperage_mA else { return nil }
        return Double(v) * Double(a) / 1_000_000
    }

    /// Charging speed in percent per minute, when the battery is actually charging.
    var chargeRatePercentPerMinute: Double? {
        guard let a = amperage_mA, a > 40, let full = rawMax_mAh, full > 0 else { return nil }
        return Double(a) / Double(full) * 100 / 60
    }

    /// Estimated minutes to reach `target` percent while charging.
    func minutes(toReach target: Int, from percent: Int) -> Int? {
        guard target > percent, let rate = chargeRatePercentPerMinute, rate > 0 else { return nil }
        return Int((Double(target - percent) / rate).rounded(.up))
    }
}

enum BatteryReader {
    static func snapshot() -> BatterySnapshot {
        var s = BatterySnapshot()
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else { return s }

        for source in list {
            guard let d = IOPSGetPowerSourceDescription(blob, source)?.takeUnretainedValue() as? [String: Any],
                  (d[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType,
                  let current = d[kIOPSCurrentCapacityKey] as? Int else { continue }
            let maximum = d[kIOPSMaxCapacityKey] as? Int ?? 100
            s.percent = maximum > 0 ? Int((Double(current) * 100 / Double(maximum)).rounded()) : current
            s.percent = min(100, max(0, s.percent))
            s.acPowered = (d[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue
            s.isCharging = d[kIOPSIsChargingKey] as? Bool ?? false
            s.isCharged = d[kIOPSIsChargedKey] as? Bool ?? false
            if let t = d[kIOPSTimeToEmptyKey] as? Int, t > 0 { s.minutesToEmpty = t }
            if let t = d[kIOPSTimeToFullChargeKey] as? Int, t > 0 { s.minutesToFull = t }
            s.valid = true
            break
        }
        return s
    }
}

/// Reads individual AppleSmartBattery properties from a cached registry entry.
/// v1 serialized the *entire* property tree (incl. large BatteryData tables) every 2 seconds.
final class SmartBatteryReader {
    private var service: io_registry_entry_t = 0

    deinit {
        if service != 0 { IOObjectRelease(service) }
    }

    private func entry() -> io_registry_entry_t? {
        if service == 0 {
            service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        }
        return service == 0 ? nil : service
    }

    private func property(_ key: String) -> Any? {
        guard let e = entry() else { return nil }
        return IORegistryEntryCreateCFProperty(e, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    static func int(_ value: Any?) -> Int? {
        // Signed values (Amperage) are published as 64-bit patterns; int64Value restores the sign.
        guard let n = value as? NSNumber else { return nil }
        return Int(truncatingIfNeeded: n.int64Value)
    }

    func telemetry() -> BatteryTelemetry {
        var t = BatteryTelemetry()
        guard entry() != nil else { return t }

        t.voltage_mV = Self.int(property("Voltage"))
        t.amperage_mA = Self.int(property("InstantAmperage")) ?? Self.int(property("Amperage"))
        t.rawCurrent_mAh = Self.int(property("AppleRawCurrentCapacity"))
        t.rawMax_mAh = Self.int(property("AppleRawMaxCapacity"))
        t.nominal_mAh = Self.int(property("NominalChargeCapacity"))
        t.design_mAh = Self.int(property("DesignCapacity"))
        t.cycleCount = Self.int(property("CycleCount"))
        t.designCycleCount = Self.int(property("DesignCycleCount9C"))
        if let raw = Self.int(property("Temperature")) {
            t.temperatureC = Double(raw) / 100          // hundredths of °C on Apple Silicon
        }
        if let telemetry = property("PowerTelemetryData") as? [String: Any] {
            t.systemLoad_mW = Self.int(telemetry["SystemLoad"])
            t.systemPowerIn_mW = Self.int(telemetry["SystemPowerIn"])
        }
        if let adapter = IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any] {
            t.adapterWatts = Self.int(adapter[kIOPSPowerAdapterWattsKey]).flatMap { $0 > 0 ? $0 : nil }
            t.adapterName = adapter["Name"] as? String
        }

        if t.voltage_mV == nil {           // registry entry went away: look it up again next time
            IOObjectRelease(service)
            service = 0
        }
        return t
    }
}

/// Real-time power numbers from the SMC, refreshed by the firmware about once a second
/// (the AppleSmartBattery registry values only change every 20–60 s). Reading needs no root.
final class SMCPowerReader {
    private let smc = SMC()

    /// Overlays live values onto slower registry telemetry.
    func overlay(_ base: BatteryTelemetry) -> BatteryTelemetry {
        var t = base
        if let system = smc.float("PSTR"), system.isFinite, system >= 0 { t.systemLoad_mW = Int(system * 1000) }
        if let input = smc.float("PDTR"), input.isFinite, input >= 0 { t.systemPowerIn_mW = Int(input * 1000) }
        if let current = smc.int16("B0AC") { t.amperage_mA = current }
        if let voltage = smc.uint16("B0AV"), voltage > 0 { t.voltage_mV = voltage }
        return t
    }
}
