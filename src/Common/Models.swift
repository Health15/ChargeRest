import Foundation

// MARK: - JSON

enum JSONCoding {
    static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .secondsSince1970
        return e
    }

    static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        return d
    }
}

extension KeyedDecodingContainer {
    /// Missing or malformed keys fall back to a default instead of failing the whole document.
    /// (v1 silently reset the limit to 80 % whenever a single key was missing.)
    func value<T: Decodable>(_ key: Key, default fallback: T) -> T {
        (try? decodeIfPresent(T.self, forKey: key)) ?? fallback
    }
}

// MARK: - User configuration (written by the app / CLI, read by the daemon)

struct ChargeConfig: Codable, Equatable {
    var limit: Int = Constants.defaultLimit
    var enabled: Bool = true
    var dischargeToLimit: Bool = false
    /// Non-nil while "charge to 100 % once" is requested. The daemon reports completion in its status.
    var boostRequestedAt: Date? = nil
    /// Pause charging right before sleep when the battery could pass the limit while the Mac sleeps.
    var sleepGuard: Bool = true
    /// Keep the Mac from idle-sleeping while it charges toward the limit, so it stops exactly at the limit.
    var keepAwakeUntilLimit: Bool = true
    /// Charging resumes only after the level drops `hysteresis` % below the limit (no micro-cycles).
    var hysteresis: Int = 2

    init() {}

    var isLimiting: Bool { enabled && limit < 100 }
    var effectiveLimit: Int { isLimiting ? limit : 100 }
    var resumeLevel: Int { limit - max(1, hysteresis) }

    func sanitized() -> ChargeConfig {
        var c = self
        c.limit = min(Constants.maxLimit, max(Constants.minLimit, c.limit))
        c.hysteresis = min(Constants.hysteresisRange.upperBound, max(Constants.hysteresisRange.lowerBound, c.hysteresis))
        return c
    }

    private enum CodingKeys: String, CodingKey {
        case limit, enabled, dischargeToLimit, boostRequestedAt, sleepGuard, keepAwakeUntilLimit, hysteresis
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ChargeConfig()
        limit = c.value(.limit, default: d.limit)
        enabled = c.value(.enabled, default: d.enabled)
        dischargeToLimit = c.value(.dischargeToLimit, default: d.dischargeToLimit)
        boostRequestedAt = c.value(.boostRequestedAt, default: Date?.none)
        sleepGuard = c.value(.sleepGuard, default: d.sleepGuard)
        keepAwakeUntilLimit = c.value(.keepAwakeUntilLimit, default: d.keepAwakeUntilLimit)
        hysteresis = c.value(.hysteresis, default: d.hysteresis)
        self = sanitized()
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(limit, forKey: .limit)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(dischargeToLimit, forKey: .dischargeToLimit)
        try c.encodeIfPresent(boostRequestedAt, forKey: .boostRequestedAt)
        try c.encode(sleepGuard, forKey: .sleepGuard)
        try c.encode(keepAwakeUntilLimit, forKey: .keepAwakeUntilLimit)
        try c.encode(hysteresis, forKey: .hysteresis)
    }
}

// MARK: - Daemon status (written by the daemon, read by the app / CLI)

enum ChargeMode: String, Codable, Equatable {
    case charging       // on AC, charging toward the limit
    case holding        // on AC, at/above the limit: charging paused, Mac runs from the adapter
    case sailing        // on AC, inside the hysteresis band: waiting to drop to the resume level
    case discharging    // adapter bypassed until the battery drains to the limit
    case boost          // one-time charge to 100 %
    case unlimited      // limiting is off, charging normally
    case full           // limiting is off and the battery is full
    case onBattery      // running from the battery
    case sleepGuard     // charging paused because the Mac went to sleep close to the limit
    case noControl      // this Mac exposes no writable charge-control SMC keys
    case unknown

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = ChargeMode(rawValue: raw) ?? .unknown
    }
}

struct DaemonStatus: Codable, Equatable {
    var version = ""
    var pid: Int32 = 0
    var startedAt = Date.distantPast
    var updatedAt = Date.distantPast
    var mode: ChargeMode = .unknown
    var limit = 100
    var resumeLevel = 100
    var chargeInhibited = false
    var forceDischarge = false
    var keepAwake = false
    var boostActive = false
    var boostCompletedFor: Date?
    var smcKeys: [String] = []
    var canControl = false
    var sleepGuardAt: Date?
    /// Times another component (in practice macOS "Optimized Battery Charging") re-enabled charging behind our back.
    var externalOverrides = 0
    var lastOverrideAt: Date?
    var lastOverrideNote: String?
    var lastError: String?

    init() {}

    /// Equality that ignores the heartbeat timestamp; used to avoid rewriting an unchanged file.
    func sameContent(as other: DaemonStatus) -> Bool {
        var a = self, b = other
        a.updatedAt = .distantPast
        b.updatedAt = .distantPast
        return a == b
    }

    private enum CodingKeys: String, CodingKey {
        case version, pid, startedAt, updatedAt, mode, limit, resumeLevel, chargeInhibited, forceDischarge
        case keepAwake, boostActive, boostCompletedFor, smcKeys, canControl, sleepGuardAt
        case externalOverrides, lastOverrideAt, lastOverrideNote, lastError
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = DaemonStatus()
        version = c.value(.version, default: d.version)
        pid = c.value(.pid, default: d.pid)
        startedAt = c.value(.startedAt, default: d.startedAt)
        updatedAt = c.value(.updatedAt, default: d.updatedAt)
        mode = c.value(.mode, default: d.mode)
        limit = c.value(.limit, default: d.limit)
        resumeLevel = c.value(.resumeLevel, default: d.resumeLevel)
        chargeInhibited = c.value(.chargeInhibited, default: d.chargeInhibited)
        forceDischarge = c.value(.forceDischarge, default: d.forceDischarge)
        keepAwake = c.value(.keepAwake, default: d.keepAwake)
        boostActive = c.value(.boostActive, default: d.boostActive)
        boostCompletedFor = c.value(.boostCompletedFor, default: Date?.none)
        smcKeys = c.value(.smcKeys, default: d.smcKeys)
        canControl = c.value(.canControl, default: d.canControl)
        sleepGuardAt = c.value(.sleepGuardAt, default: Date?.none)
        externalOverrides = c.value(.externalOverrides, default: d.externalOverrides)
        lastOverrideAt = c.value(.lastOverrideAt, default: Date?.none)
        lastOverrideNote = c.value(.lastOverrideNote, default: String?.none)
        lastError = c.value(.lastError, default: String?.none)
    }
}
