import Foundation

/// Knows which SMC keys control charging on this Mac and applies the desired state idempotently:
/// read → compare → write only what differs → verify by reading back.
final class ChargeHardware {
    struct KeySpec: Equatable {
        let key: String
        let on: [UInt8]
        let off: [UInt8]
    }

    /// Charging inhibit, in priority order. Firmware shipped with macOS 15+ uses CHTE; older Apple
    /// Silicon firmware uses CH0B/CH0C. Some firmware (e.g. M1 on macOS 15.1) exposes all three:
    /// all are written, the first one present is the source of truth.
    static let inhibitCandidates = [
        KeySpec(key: "CHTE", on: [0x01, 0x00, 0x00, 0x00], off: [0x00, 0x00, 0x00, 0x00]),
        KeySpec(key: "CH0B", on: [0x02], off: [0x00]),
        KeySpec(key: "CH0C", on: [0x02], off: [0x00]),
    ]

    /// Adapter bypass (forced discharge while plugged in): CHIE on newer firmware, CH0I on older.
    static let dischargeCandidates = [
        KeySpec(key: "CHIE", on: [0x08], off: [0x00]),
        KeySpec(key: "CH0I", on: [0x01], off: [0x00]),
    ]

    struct ApplyResult {
        var changed: [String] = []
        /// The primary key could not be set — the decision is NOT in effect.
        var failed: [String] = []
        /// A legacy/secondary key could not be set (informational).
        var warnings: [String] = []
        var isEmpty: Bool { changed.isEmpty && failed.isEmpty && warnings.isEmpty }
    }

    let smc: SMC
    private(set) var inhibitKeys: [KeySpec] = []
    private(set) var dischargeKeys: [KeySpec] = []

    init(smc: SMC = SMC()) {
        self.smc = smc
        detect()
    }

    func detect() {
        inhibitKeys = Self.inhibitCandidates.filter(isUsable)
        dischargeKeys = Self.dischargeCandidates.filter(isUsable)
    }

    private func isUsable(_ spec: KeySpec) -> Bool {
        guard let info = smc.info(spec.key) else { return false }
        return Int(info.size) == spec.on.count && SMC.isWritable(info)
    }

    var canControlCharging: Bool { !inhibitKeys.isEmpty }
    var canDischarge: Bool { !dischargeKeys.isEmpty }
    var keyNames: [String] { (inhibitKeys + dischargeKeys).map(\.key) }

    /// State of the primary inhibit key (nil = unreadable).
    func readInhibit() -> Bool? { readPrimary(inhibitKeys) }
    func readDischarge() -> Bool? { readPrimary(dischargeKeys) }

    private func readPrimary(_ specs: [KeySpec]) -> Bool? {
        guard let primary = specs.first, let bytes = smc.read(primary.key) else { return nil }
        return bytes.contains { $0 != 0 }
    }

    @discardableResult
    func setInhibit(_ on: Bool) -> ApplyResult { apply(inhibitKeys, on: on) }

    @discardableResult
    func setDischarge(_ on: Bool) -> ApplyResult { apply(dischargeKeys, on: on) }

    private func apply(_ specs: [KeySpec], on: Bool) -> ApplyResult {
        var result = ApplyResult()
        for (index, spec) in specs.enumerated() {
            let wanted = on ? spec.on : spec.off
            if smc.read(spec.key) == wanted { continue }      // already correct: no write
            let rc = smc.write(spec.key, wanted)
            if rc == 0 && smc.read(spec.key) == wanted {
                result.changed.append("\(spec.key)=\(on ? "on" : "off")")
            } else if index == 0 && rc != 0 {
                result.failed.append("\(spec.key)(rc=\(rc))")
            } else {
                result.warnings.append("\(spec.key)(rc=\(rc))")
            }
        }
        return result
    }
}
