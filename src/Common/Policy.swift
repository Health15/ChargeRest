import Foundation

/// Where the Mac is in its power cycle when a decision is made.
enum PowerPhase: Equatable {
    case awake
    /// `kIOMessageSystemWillSleep`: the daemon is about to be frozen, possibly for a long time.
    case goingToSleep
}

struct PolicyInput {
    var config: ChargeConfig
    var percent: Int
    var acPowered: Bool
    var isCharged: Bool
    /// Current inhibit state — the memory of the hysteresis band.
    var inhibitedNow: Bool
    var dischargingNow: Bool
    var boostActive: Bool
    var phase: PowerPhase
    /// Measured charging speed in %/min (nil when not charging or unknown).
    var chargeRate: Double?
    /// The daemon can program an RTC wake (lid closed, so the display stays dark).
    var canScheduleWake: Bool = false
}

struct PolicyDecision: Equatable {
    var inhibit: Bool
    var discharge: Bool
    var keepAwake: Bool
    var mode: ChargeMode
    var boostFinished = false
    var sleepGuardEngaged = false
    /// Keep charging through sleep, but wake the Mac after this many minutes to check again.
    var wakeAfterMinutes: Double? = nil
}

/// The charging policy as a pure function, so it can be unit-tested.
///
/// Why v1 overshot (e.g. limit 90 % → 96 %), confirmed by `pmset -g log` on this Mac:
///  1. When the Mac went to sleep *below* the limit with charging enabled, nobody could stop it:
///     the daemon is frozen during sleep and only runs again at the next maintenance DarkWake
///     (~15–18 min on AC). Logged: 89 % → 94 % (26 Nov) and 86 % → 92 % (1 Dec) during sleep.
///  2. macOS "Optimized Battery Charging" can switch charging back on while the Mac sleeps
///     (logged: 92 % → 96 % at 05:21–05:38 next to PowerUIAgent "com.apple.obc" wakes).
///
/// Fixes encoded here: a sleep guard that pauses charging before sleep whenever the battery could
/// reach the limit while the daemon cannot act, an idle-sleep assertion while charging toward the
/// limit, a hysteresis band, and limit enforcement that does not depend on the power source.
enum ChargePolicy {
    /// Longest time the daemon may stay frozen: on AC macOS does a maintenance DarkWake every
    /// 15–18 min (longest gap in this Mac's log: 1070 s).
    static let sleepWindowMinutes = 18.0
    static let sleepSafetyFactor = 1.25
    static let minSleepMargin = 2
    static let maxSleepMargin = 40

    /// Charging speed to expect while asleep (%/min). A sleeping Mac consumes almost nothing, so the
    /// battery charges faster than the rate measured while awake under load. Lithium cells taper
    /// above ~80 %. Values sit above what this MacBook Air M1 logged while sleeping on AC:
    /// 52→70 % 0.95/min, 70→80 % 0.63/min, 80→89 % 0.57/min, 86→92 % 0.33/min.
    static func assumedSleepRate(percent: Int) -> Double {
        switch percent {
        case ..<60: return 1.1
        case ..<80: return 0.8
        default:    return 0.6
        }
    }

    /// Fastest plausible charging while asleep (%/min) — used to time a check-up wake.
    static func maxSleepRate(percent: Int, measured: Double?) -> Double {
        max(measured ?? 0, assumedSleepRate(percent: percent)) * sleepSafetyFactor
    }

    /// When to wake up so that even at the fastest plausible rate the battery is still below the limit.
    static func minutesBeforeLimit(percent: Int, limit: Int, rate: Double?) -> Double {
        let headroom = Double(limit - percent) - 0.5
        return max(2, headroom / maxSleepRate(percent: percent, measured: rate))
    }

    /// How many percent the battery could gain while the daemon is frozen.
    static func sleepMargin(rate: Double?, percent: Int) -> Int {
        let r = max(rate ?? 0, assumedSleepRate(percent: percent))
        let margin = Int((r * sleepWindowMinutes * sleepSafetyFactor).rounded(.up))
        return min(maxSleepMargin, max(minSleepMargin, margin))
    }

    static func decide(_ input: PolicyInput) -> PolicyDecision {
        let config = input.config
        let percent = input.percent
        var boostFinished = false

        // One-time charge to 100 %.
        if input.boostActive {
            if percent >= 100 || (input.acPowered && input.isCharged) {
                boostFinished = true                 // done: fall through to the normal limit
            } else {
                return PolicyDecision(inhibit: false, discharge: false, keepAwake: false,
                                      mode: input.acPowered ? .boost : .onBattery)
            }
        }

        // Limiting switched off (or limit 100 %): behave like stock macOS.
        guard config.isLimiting else {
            let mode: ChargeMode = !input.acPowered ? .onBattery
                : ((percent >= 100 || input.isCharged) ? .full : .unlimited)
            return PolicyDecision(inhibit: false, discharge: false, keepAwake: false,
                                  mode: mode, boostFinished: boostFinished)
        }

        let limit = config.limit

        // Forced discharge down to the limit — only while awake. It is started only on AC and,
        // once running, continues even though macOS then reports "Battery Power".
        var discharge = false
        if config.dischargeToLimit && input.phase == .awake && percent > limit {
            discharge = input.dischargingNow || input.acPowered
        }

        // Inhibit with hysteresis. Applied regardless of the power source, so plugging in at or
        // above the limit never starts a charge — not even for a few seconds.
        var inhibit: Bool
        if discharge || percent >= limit {
            inhibit = true
        } else if percent <= config.resumeLevel {
            inhibit = false
        } else {
            inhibit = input.inhibitedNow
        }

        // Sleep guard: once asleep we cannot stop at the limit, so pause now if the battery could
        // reach it before the next chance to act.
        var guardEngaged = false
        var wakeAfter: Double? = nil
        if input.phase == .goingToSleep && config.sleepGuard && !inhibit && input.acPowered {
            if percent + sleepMargin(rate: input.chargeRate, percent: percent) >= limit {
                if input.canScheduleWake {
                    // Keep charging, but be back before the battery can reach the limit.
                    wakeAfter = minutesBeforeLimit(percent: percent, limit: limit, rate: input.chargeRate)
                } else {
                    inhibit = true
                    guardEngaged = true
                }
            }
        }

        // While charging toward the limit, keep the Mac from idle-sleeping so it stops exactly there.
        let keepAwake = config.keepAwakeUntilLimit && input.phase == .awake
            && input.acPowered && !inhibit && percent < limit

        let mode: ChargeMode
        if discharge { mode = .discharging }
        else if !input.acPowered { mode = .onBattery }
        else if guardEngaged { mode = .sleepGuard }
        else if inhibit { mode = percent >= limit ? .holding : .sailing }
        else { mode = .charging }

        return PolicyDecision(inhibit: inhibit, discharge: discharge, keepAwake: keepAwake, mode: mode,
                              boostFinished: boostFinished, sleepGuardEngaged: guardEngaged,
                              wakeAfterMinutes: wakeAfter)
    }
}
