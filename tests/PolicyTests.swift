import Foundation

// Minimal test runner (no XCTest needed): `make test`.

var failures = 0
var passed = 0

func check(_ condition: @autoclosure () -> Bool, _ name: String, file: StaticString = #file, line: UInt = #line) {
    if condition() {
        passed += 1
    } else {
        failures += 1
        print("  ✗ \(name)  (\(file):\(line))")
    }
}

func input(_ percent: Int, ac: Bool = true, limit: Int = 90, inhibited: Bool = false, discharging: Bool = false,
           phase: PowerPhase = .awake, rate: Double? = nil, boost: Bool = false, charged: Bool = false,
           lidClosed: Bool = false, configure: (inout ChargeConfig) -> Void = { _ in }) -> PolicyInput {
    var c = ChargeConfig()
    c.limit = limit
    configure(&c)
    return PolicyInput(config: c.sanitized(), percent: percent, acPowered: ac, isCharged: charged,
                       inhibitedNow: inhibited, dischargingNow: discharging, boostActive: boost,
                       phase: phase, chargeRate: rate, canScheduleWake: lidClosed)
}

func decide(_ i: PolicyInput) -> PolicyDecision { ChargePolicy.decide(i) }

// MARK: - Unit tests

func testBasics() {
    print("• basic limiting")
    var d = decide(input(55))
    check(!d.inhibit && d.mode == .charging && d.keepAwake, "below the limit on AC charges and keeps the Mac awake")
    d = decide(input(90))
    check(d.inhibit && d.mode == .holding && !d.keepAwake, "at the limit charging pauses")
    d = decide(input(96))
    check(d.inhibit && d.mode == .holding, "above the limit charging stays paused")
    d = decide(input(89, inhibited: true))
    check(d.inhibit && d.mode == .sailing, "inside the hysteresis band an active pause is kept")
    d = decide(input(89, inhibited: false))
    check(!d.inhibit && d.mode == .charging, "inside the band an active charge continues to the limit")
    d = decide(input(88, inhibited: true))
    check(!d.inhibit, "at the resume level (limit − 2) charging resumes")
    d = decide(input(89, inhibited: true) { $0.hysteresis = 1 })
    check(!d.inhibit, "hysteresis 1 resumes at limit − 1")
}

func testUnplugged() {
    print("• unplugged")
    var d = decide(input(93, ac: false, inhibited: false))
    check(d.inhibit && d.mode == .onBattery, "on battery above the limit the pause is armed, so plugging in never starts a charge")
    d = decide(input(70, ac: false, inhibited: true))
    check(!d.inhibit && !d.keepAwake, "on battery below the resume level charging is re-armed")
    d = decide(input(89, ac: false, inhibited: true))
    check(d.inhibit, "on battery inside the band the state is kept")
}

func testSleepGuard() {
    print("• sleep guard")
    var d = decide(input(86, phase: .goingToSleep, rate: 0.4))
    check(d.inhibit && d.sleepGuardEngaged && d.mode == .sleepGuard, "86 % → 90 % limit: charging pauses before sleep")
    d = decide(input(89, phase: .goingToSleep, rate: 0.3))
    check(d.inhibit && d.sleepGuardEngaged, "89 %: pauses before sleep")
    d = decide(input(40, phase: .goingToSleep, rate: 1.0))
    check(!d.inhibit && !d.sleepGuardEngaged, "40 %: far from the limit, keeps charging while asleep")
    d = decide(input(86, phase: .goingToSleep, rate: 0.4) { $0.sleepGuard = false })
    check(!d.inhibit, "guard disabled: v1 behaviour")
    d = decide(input(86, ac: false, phase: .goingToSleep))
    check(!d.sleepGuardEngaged, "guard is irrelevant on battery")
    d = decide(input(75, phase: .goingToSleep, rate: 0.1))
    check(d.inhibit, "a low awake rate (Mac under load) does not hide the faster sleep rate")
    d = decide(input(60, phase: .goingToSleep, rate: 0.1))
    check(!d.inhibit, "60 % → 90 %: enough headroom for one sleep period")
    check(!decide(input(86, phase: .goingToSleep, rate: 0.4)).keepAwake, "no keep-awake assertion when going to sleep")
    check(ChargePolicy.sleepMargin(rate: nil, percent: 85) == 14, "margin at 85 % without a measured rate is 14 %")
    check(ChargePolicy.sleepMargin(rate: 3.0, percent: 30) == 40, "margin is capped at 40 %")
}

func testScheduledWake() {
    print("• lid closed: keep charging, wake up in time")
    var d = decide(input(76, phase: .goingToSleep, rate: 0.56, lidClosed: true))
    check(!d.inhibit && d.mode == .charging, "76 % with the lid closed keeps charging (2 Dec: it stopped at 76 %)")
    check((d.wakeAfterMinutes ?? 0) > 10 && (d.wakeAfterMinutes ?? 99) < 14, "wake is planned before the fastest charge could reach 90 %")
    d = decide(input(89, phase: .goingToSleep, rate: 0.3, lidClosed: true))
    check(!d.inhibit && d.wakeAfterMinutes == 2, "one point below: check again in 2 min")
    d = decide(input(90, phase: .goingToSleep, lidClosed: true))
    check(d.inhibit && d.wakeAfterMinutes == nil, "at the limit: pause, no wake needed")
    d = decide(input(40, phase: .goingToSleep, rate: 1.0, lidClosed: true))
    check(!d.inhibit && d.wakeAfterMinutes == nil, "far below: no extra wake")
    d = decide(input(86, phase: .goingToSleep, rate: 0.4, lidClosed: false))
    check(d.inhibit && d.wakeAfterMinutes == nil, "lid open: never wake the display at night, pause instead")
}

func testDischarge() {
    print("• discharge to limit")
    var d = decide(input(95, limit: 80) { $0.dischargeToLimit = true })
    check(d.discharge && d.inhibit && d.mode == .discharging, "on AC above the limit the adapter is bypassed")
    d = decide(input(90, ac: false, limit: 80, inhibited: true, discharging: true) { $0.dischargeToLimit = true })
    check(d.discharge, "continues although macOS reports battery power while bypassed")
    d = decide(input(80, ac: false, limit: 80, inhibited: true, discharging: true) { $0.dischargeToLimit = true })
    check(!d.discharge && d.inhibit, "stops at the limit and holds")
    d = decide(input(95, ac: false, limit: 80) { $0.dischargeToLimit = true })
    check(!d.discharge, "never starts on battery")
    d = decide(input(95, limit: 80, discharging: true, phase: .goingToSleep) { $0.dischargeToLimit = true })
    check(!d.discharge && d.inhibit, "before sleep the adapter is restored and charging stays paused")
    d = decide(input(95, limit: 80))
    check(!d.discharge && d.inhibit && d.mode == .holding, "without the option the battery just holds above the limit")
}

func testBoostAndOff() {
    print("• boost / limit off")
    var d = decide(input(92, inhibited: true, boost: true))
    check(!d.inhibit && d.mode == .boost, "boost charges past the limit")
    d = decide(input(92, inhibited: true, phase: .goingToSleep, boost: true))
    check(!d.inhibit, "boost keeps charging through sleep")
    d = decide(input(100, inhibited: false, boost: true, charged: true))
    check(d.boostFinished && d.inhibit && d.mode == .holding, "boost finishes at 100 % and the limit applies again")
    d = decide(input(97, limit: 100))
    check(!d.inhibit && d.mode == .unlimited, "limit 100 % = stock behaviour")
    d = decide(input(97) { $0.enabled = false })
    check(!d.inhibit && !d.discharge && !d.keepAwake, "disabled = stock behaviour")
}

func testConfigDecoding() {
    print("• config decoding")
    let decoder = JSONCoding.decoder()
    let v1 = #"{"dischargeToLimit":false,"enabled":true,"oneTimeChargeTo100":false,"limit":90}"#
    let c1 = try? decoder.decode(ChargeConfig.self, from: Data(v1.utf8))
    check(c1?.limit == 90 && c1?.sleepGuard == true && c1?.hysteresis == 2, "v1 config migrates with new defaults")
    let bad = #"{"limit":"abc","hysteresis":99}"#
    let c2 = try? decoder.decode(ChargeConfig.self, from: Data(bad.utf8))
    check(c2?.limit == Constants.defaultLimit && c2?.hysteresis == 10, "malformed values fall back / clamp instead of failing")
    let low = try? decoder.decode(ChargeConfig.self, from: Data(#"{"limit":7}"#.utf8))
    check(low?.limit == Constants.minLimit, "limit below the minimum is clamped")
    var c = ChargeConfig()
    c.boostRequestedAt = Date(timeIntervalSince1970: 1_800_000_000.25)
    let data = try? JSONCoding.encoder().encode(c)
    let back = data.flatMap { try? decoder.decode(ChargeConfig.self, from: $0) }
    check(back == c, "round trip keeps the exact boost timestamp")
    let v1Status = #"{"chargingInhibited":false,"activeLimit":85,"lastUpdate":817843911.05,"statusMessage":"x"}"#
    let s = try? decoder.decode(DaemonStatus.self, from: Data(v1Status.utf8))
    check(s?.mode == .unknown && s?.pid == 0, "a v1 status file decodes without crashing")
}

// MARK: - Replay of the overnight overshoots found in `pmset -g log`

/// Charging speed of this MacBook Air M1 while asleep on AC (%/min), from the log.
func sleepChargeRate(_ p: Double) -> Double {
    switch p {
    case ..<60: return 0.95
    case ..<80: return 0.63
    case ..<88: return 0.5
    default: return 0.33
    }
}

enum Generation { case v1, v2 }

/// Simulates a night on AC: sleep periods of `sleepMinutes` broken by maintenance DarkWakes of
/// `darkWakeMinutes`. The daemon can only act while awake. Returns the highest level reached.
func simulateNight(_ gen: Generation, start: Double, limit: Int, hours: Double,
                   sleepMinutes: Double = 16, darkWakeMinutes: Double = 2) -> (peak: Double, end: Double) {
    var config = ChargeConfig()
    config.limit = limit
    var p = start
    var inhibited = false
    var pausedForSleep = false
    var peak = p
    var t = 0.0
    var awake = true

    func evaluate(_ phase: PowerPhase) {
        switch gen {
        case .v1:   // v1: charge if below the limit, pause at/above it; no sleep hook
            if phase == .awake { inhibited = Int(p) >= limit }
        case .v2:   // mirrors ChargeDaemon.evaluate
            var inhibitedNow = inhibited
            if phase == .awake && pausedForSleep {
                inhibitedNow = false
                pausedForSleep = false
            }
            let d = ChargePolicy.decide(PolicyInput(config: config, percent: Int(p), acPowered: true, isCharged: false,
                                                    inhibitedNow: inhibitedNow, dischargingNow: false, boostActive: false,
                                                    phase: phase, chargeRate: inhibited ? nil : 0.4))
            inhibited = d.inhibit
            if d.sleepGuardEngaged { pausedForSleep = true }
        }
    }

    while t < hours * 60 {
        if awake {
            // ~1-minute steps while awake: the daemon reacts to every percent change
            for _ in 0..<Int(darkWakeMinutes) {
                evaluate(.awake)
                if !inhibited { p += sleepChargeRate(p) * 0.8 }
                peak = max(peak, p)
                t += 1
            }
            evaluate(.goingToSleep)
            awake = false
        } else {
            var slept = 0.0
            while slept < sleepMinutes {          // nobody can intervene here
                if !inhibited && p < 100 { p = min(100, p + sleepChargeRate(p) * 0.5) }
                peak = max(peak, p)
                slept += 0.5
            }
            t += sleepMinutes
            awake = true
        }
    }
    return (peak, p)
}

func testOvernightReplay() {
    print("• overnight replay (limit 90 %)")
    let scenarios: [(String, Double)] = [("1 Dec: sleep at 86 %", 86), ("26 Nov: sleep at 80 %", 80),
                                          ("plugged in at 50 %", 50), ("plugged in at 20 %", 20)]
    for (name, start) in scenarios {
        let old = simulateNight(.v1, start: start, limit: 90, hours: 8)
        let new = simulateNight(.v2, start: start, limit: 90, hours: 8)
        print(String(format: "    %-24@ v1 peak %5.1f %%   v2 peak %5.1f %%, morning %5.1f %%",
                     name as NSString, old.peak, new.peak, new.end))
        check(old.peak > 91, "\(name): v1 overshoots (reproduces the bug)")
        check(new.peak < 91, "\(name): v2 never exceeds the limit")
        check(new.end >= 89.5, "\(name): v2 still reaches the limit by morning")
    }
}

/// Lid closed all night: macOS sends no sleep/wake messages, so every DarkWake is evaluated as
/// "may fall asleep now". Scheduled wakes cut a sleep short.
func simulateLidClosed(start: Double, limit: Int, hours: Double) -> (peak: Double, end: Double, wakes: Int) {
    var config = ChargeConfig()
    config.limit = limit
    var p = start, peak = start, t = 0.0, inhibited = false, wakes = 0
    var wakeAfter: Double? = nil
    while t < hours * 60 {
        // DarkWake (~1 min): evaluate as goingToSleep
        let d = ChargePolicy.decide(PolicyInput(config: config, percent: Int(p), acPowered: true, isCharged: false,
                                                inhibitedNow: inhibited, dischargingNow: false, boostActive: false,
                                                phase: .goingToSleep, chargeRate: inhibited ? nil : 0.5, canScheduleWake: true))
        inhibited = d.inhibit
        wakeAfter = d.wakeAfterMinutes
        if !inhibited { p += sleepChargeRate(p) }
        t += 1
        // sleep until the next maintenance wake or our scheduled one
        let sleep = min(16, wakeAfter ?? 16)
        if wakeAfter != nil && wakeAfter! < 16 { wakes += 1 }
        var slept = 0.0
        while slept < sleep {
            if !inhibited { p = min(100, p + sleepChargeRate(p) * 0.5) }
            peak = max(peak, p); slept += 0.5
        }
        t += sleep
    }
    return (peak, p, wakes)
}

func testLidClosedNight() {
    print("• lid closed all night (limit 90 %)")
    for start in [67.0, 50.0, 20.0] {
        let r = simulateLidClosed(start: start, limit: 90, hours: 8)
        print(String(format: "    plugged in at %2.0f %%: peak %5.1f %%, morning %5.1f %%, extra wakes %d", start, r.peak, r.end, r.wakes))
        check(r.peak < 91, "from \(Int(start)) %: never above the limit")
        check(r.end >= 89, "from \(Int(start)) %: reaches the limit with the lid closed")
    }
}

@main
struct PolicyTests {
    static func main() {
        testBasics()
        testUnplugged()
        testSleepGuard()
        testScheduledWake()
        testLidClosedNight()
        testDischarge()
        testBoostAndOff()
        testConfigDecoding()
        testOvernightReplay()
        print(failures == 0 ? "✅ \(passed) checks passed" : "❌ \(failures) of \(passed + failures) checks failed")
        exit(failures == 0 ? 0 : 1)
    }
}
