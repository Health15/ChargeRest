import Foundation
import IOKit
import IOKit.pwr_mgt

// MARK: - Logging

setvbuf(stdout, nil, _IOLBF, 0)

private let logDateFormatter: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return f
}()

func log(_ message: String) {
    print("\(logDateFormatter.string(from: Date())) \(message)")
}

// iokit_common_msg() macros are not imported into Swift.
private let kMessageCanSystemSleep: UInt32 = 0xE000_0270
private let kMessageSystemWillSleep: UInt32 = 0xE000_0280
private let kMessageSystemWillNotSleep: UInt32 = 0xE000_0290
private let kMessageSystemHasPoweredOn: UInt32 = 0xE000_0300

// MARK: - Full wake vs DarkWake

enum SystemPower {
    private static var rootDomain: io_registry_entry_t = 0

    /// IOPMrootDomain "System Capabilities": CPU 0x1, Graphics 0x2, Audio 0x4, Network 0x8.
    /// Full wake = 15; a DarkWake has no graphics bit.
    private static func property(_ key: String) -> Any? {
        if rootDomain == 0 {
            rootDomain = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        }
        guard rootDomain != 0 else { return nil }
        return IORegistryEntryCreateCFProperty(rootDomain, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    static func isFullWake() -> Bool {
        guard let value = property("System Capabilities") as? NSNumber else { return true }
        return value.intValue & 0x2 != 0
    }

    /// Lid closed: a scheduled wake stays dark (no display), so it is safe to use at night.
    static func isLidClosed() -> Bool {
        (property("AppleClamshellState") as? Bool) ?? false
    }
}

/// RTC wake events programmed through powerd (root only). Visible in `pmset -g sched`.
enum WakeScheduler {
    private static let owner = "com.chargerest.daemon" as CFString
    private static let type = "wake" as CFString          // kIOPMAutoWake
    private(set) static var pending: Date?

    /// Keeps the earliest wake: an already scheduled earlier wake is safe and is left alone.
    static func schedule(at date: Date) -> Bool {
        if let pending, pending > Date().addingTimeInterval(20), pending <= date { return true }
        cancel()
        let ok = IOPMSchedulePowerEvent(date as CFDate, owner, type) == kIOReturnSuccess
        if ok { pending = date }
        return ok
    }

    static func cancel() {
        guard let date = pending else { return }
        IOPMCancelScheduledPowerEvent(date as CFDate, owner, type)
        pending = nil
    }

    /// Removes wakes left over by a previous daemon instance.
    static func cancelStale() {
        guard let events = IOPMCopyScheduledPowerEvents()?.takeRetainedValue() as? [[String: Any]] else { return }
        for event in events where (event[kIOPMPowerEventAppNameKey] as? String) == (owner as String) {
            if let date = event[kIOPMPowerEventTimeKey] as? Date {
                IOPMCancelScheduledPowerEvent(date as CFDate, owner, type)
            }
        }
    }
}

// MARK: - Daemon

/// Event-driven charge controller. Everything runs on one serial queue:
///  • power source changes (libnotify from powerd) → re-evaluate within 250 ms
///  • config changes from the app / CLI            → re-evaluate immediately
///  • system sleep / wake (IORegisterForSystemPower) → sleep guard, re-check right after every wake
///  • a slow safety timer (30 s on AC, 3 min on battery) that re-asserts the SMC state
/// v1 polled every 10 s with Thread.sleep, so it never ran a run loop and its config-change
/// notification was never delivered.
final class ChargeDaemon {
    private let queue = DispatchQueue(label: "com.chargerest.daemon")
    private let hardware = ChargeHardware()
    private let smartBattery = SmartBatteryReader()

    private var config = ChargeConfig()
    private var status = DaemonStatus()
    private var lastWritten: DaemonStatus?
    private var lastWriteAt = Date.distantPast

    private var applied: (inhibit: Bool, discharge: Bool)?
    /// The last decision was fully written and verified (only then is a later mismatch someone else's doing).
    private var appliedVerified = false
    private var warnedKeys: Set<String> = []
    private var lastLimit: Int?
    private var lastAcPowered: Bool?
    private var pausedForSleep = false
    /// Between kIOMessageSystemWillSleep and the next wake. Pausing charging before sleep itself
    /// triggers a power-source notification; without this flag that debounced evaluation would run
    /// as "awake" a few hundred ms later and switch charging back on right before the Mac sleeps.
    private var enteringSleep = false
    private var keepAwakeAssertion: IOPMAssertionID = 0

    private var timer: DispatchSourceTimer?
    private var timerInterval: TimeInterval = 0
    private var debounce: DispatchWorkItem?
    private var signalSources: [DispatchSourceSignal] = []
    private var notifyTokens: [Int32] = []

    private var rootPort: io_connect_t = 0
    private var powerNotifyPort: IONotificationPortRef?
    private var powerNotifier: io_object_t = 0

    private struct SleepRecord {
        let at: Date
        let percent: Int
        let inhibited: Bool
        let acPowered: Bool
    }
    private var sleepRecord: SleepRecord?
    private var lastOverrideAt = Date.distantPast

    func run() -> Never {
        queue.async { self.start() }
        dispatchMain()
    }

    // MARK: Startup

    private func start() {
        trimLogIfNeeded()
        log("ChargeRest daemon \(Constants.version) started (pid \(getpid()))")

        if let previous = StatusStore.load() {          // keep history across restarts
            status.externalOverrides = previous.externalOverrides
            status.lastOverrideAt = previous.lastOverrideAt
            status.lastOverrideNote = previous.lastOverrideNote
            status.sleepGuardAt = previous.sleepGuardAt
            status.boostCompletedFor = previous.boostCompletedFor
        }
        status.version = Constants.version
        status.pid = getpid()
        status.startedAt = Date()
        status.smcKeys = hardware.keyNames
        status.canControl = hardware.canControlCharging

        if hardware.canControlCharging {
            log("SMC keys: inhibit \(hardware.inhibitKeys.map(\.key)), discharge \(hardware.dischargeKeys.map(\.key))")
        } else {
            log("⚠️ No writable charge-control SMC keys — charging cannot be limited on this Mac")
        }

        config = ConfigStore.load() ?? ChargeConfig()
        lastLimit = config.limit
        WakeScheduler.cancelStale()

        installSignalHandlers()
        observeNotifications()
        observeSleepWake()
        evaluate("startup")
    }

    // MARK: Evaluation

    private func scheduleEvaluate(_ reason: String, after delay: TimeInterval = 0.25) {
        debounce?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.evaluate(reason) }
        debounce = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func evaluate(_ reason: String, phase requestedPhase: PowerPhase = .awake) {
        debounce?.cancel()
        debounce = nil
        // macOS does NOT notify user-space clients about DarkWakes or the "Maintenance Sleep" that
        // follows them (verified on this Mac, 2 Dec). So instead of trusting messages, ask the root
        // domain directly: without the graphics capability the Mac is in a DarkWake and can fall
        // asleep again at any moment, unannounced — the sleep guard must stay engaged.
        let fullWake = SystemPower.isFullWake()
        if fullWake { enteringSleep = false }
        let phase: PowerPhase = (enteringSleep || !fullWake) ? .goingToSleep : requestedPhase

        if let fresh = ConfigStore.load() { config = fresh }     // keep the last good config if unreadable

        let battery = BatteryReader.snapshot()
        guard battery.valid else {
            // v1 treated "no data" as "on battery" and re-enabled charging. Now: do nothing.
            log("\(reason): battery state unavailable — SMC left untouched")
            rearmTimer(acPowered: true)
            return
        }

        if !hardware.canControlCharging {
            hardware.detect()                       // the SMC may not have been ready at boot
            if hardware.canControlCharging {
                status.smcKeys = hardware.keyNames
                status.canControl = true
                log("SMC keys found: \(hardware.keyNames)")
            }
        }
        guard hardware.canControlCharging else {
            status.mode = .noControl
            status.lastError = "На этом Mac нет доступных ключей SMC для управления зарядкой"
            publishStatus()
            rearmTimer(acPowered: battery.acPowered)
            return
        }

        let actualInhibit = hardware.readInhibit()
        let actualDischarge = hardware.canDischarge ? hardware.readDischarge() : false

        // Something else (in practice macOS Optimized Battery Charging) switched charging back on.
        if let applied, applied.inhibit, appliedVerified, actualInhibit != true {
            noteOverride("Зарядку снова включил не ChargeRest (\(battery.percent)%, \(reason))")
        }

        var boostActive = false
        if let requested = config.boostRequestedAt {
            let completed = status.boostCompletedFor.map { abs($0.timeIntervalSince(requested)) < 1 } ?? false
            boostActive = !completed && Date().timeIntervalSince(requested) < Constants.boostTimeout
        }

        var inhibitedNow = actualInhibit ?? applied?.inhibit ?? false
        if phase == .awake && pausedForSleep {
            inhibitedNow = false          // the pause was only for sleep: continue up to the limit
            pausedForSleep = false
        }
        if let last = lastLimit, config.limit > last {
            inhibitedNow = false          // limit raised: leave the hysteresis band right away
        }
        if lastAcPowered == false && battery.acPowered {
            inhibitedNow = false          // just plugged in: the user expects charging now, not at limit − N %
        }
        lastAcPowered = battery.acPowered
        lastLimit = config.limit

        // Only the sleep decision needs the charging speed (a few registry reads).
        let rate = phase == .goingToSleep ? smartBattery.telemetry().chargeRatePercentPerMinute : nil

        var input = PolicyInput(
            config: config,
            percent: battery.percent,
            acPowered: battery.acPowered,
            isCharged: battery.isCharged,
            inhibitedNow: inhibitedNow,
            dischargingNow: actualDischarge ?? applied?.discharge ?? false,
            boostActive: boostActive,
            phase: phase,
            chargeRate: rate,
            canScheduleWake: SystemPower.isLidClosed())
        var decision = ChargePolicy.decide(input)

        // Lid closed near the limit: keep charging and program a wake to check again in time.
        // If powerd refuses the wake, fall back to pausing (the old sleep guard).
        var wakeNote = ""
        if let minutes = decision.wakeAfterMinutes {
            let at = Date().addingTimeInterval(minutes * 60)
            if WakeScheduler.schedule(at: at) {
                wakeNote = String(format: ", wake in %.0f min", minutes)
            } else {
                log("⚠️ could not schedule a wake — pausing charging instead")
                input.canScheduleWake = false
                decision = ChargePolicy.decide(input)
            }
        } else if WakeScheduler.pending != nil && (decision.inhibit || !battery.acPowered || phase == .awake) {
            WakeScheduler.cancel()
        }

        // Apply — never bypass the adapter while charging is still allowed.
        var result = ChargeHardware.ApplyResult()
        func merge(_ r: ChargeHardware.ApplyResult) {
            result.changed += r.changed
            result.failed += r.failed
            result.warnings += r.warnings
        }
        if decision.discharge {
            merge(hardware.setInhibit(true))
            merge(hardware.setDischarge(true))
        } else {
            if hardware.canDischarge { merge(hardware.setDischarge(false)) }
            merge(hardware.setInhibit(decision.inhibit))
        }
        applied = (decision.inhibit, decision.discharge)
        appliedVerified = result.failed.isEmpty
        setKeepAwake(decision.keepAwake)

        // Legacy keys some firmware keeps but ignores: report once, never treat as an error.
        for warning in result.warnings where !warnedKeys.contains(String(warning.prefix(4))) {
            warnedKeys.insert(String(warning.prefix(4)))
            log("note: secondary key \(warning) did not keep its value (ignored)")
        }

        if decision.boostFinished, let requested = config.boostRequestedAt {
            status.boostCompletedFor = requested
            log("Разовая зарядка до 100% завершена")
        }
        if decision.sleepGuardEngaged {
            pausedForSleep = true
            status.sleepGuardAt = Date()
        }

        if !result.isEmpty || decision.mode != status.mode || phase == .goingToSleep {
            var line = "\(reason): \(battery.percent)% \(battery.acPowered ? "AC" : "battery"), "
                + "limit \(config.effectiveLimit)% → \(decision.mode.rawValue)"
            if phase == .goingToSleep {
                let margin = ChargePolicy.sleepMargin(rate: rate, percent: battery.percent)
                line += String(format: " (rate %.2f %%/min, sleep margin %d%%)", rate ?? 0, margin) + wakeNote
            }
            if !result.changed.isEmpty { line += " [\(result.changed.joined(separator: ", "))]" }
            if !result.failed.isEmpty { line += " FAILED: \(result.failed.joined(separator: ", "))" }
            log(line)
        }

        status.mode = decision.mode
        status.limit = config.effectiveLimit
        status.resumeLevel = config.isLimiting ? config.resumeLevel : 100
        status.chargeInhibited = decision.inhibit
        status.forceDischarge = decision.discharge
        status.keepAwake = decision.keepAwake
        status.boostActive = boostActive && !decision.boostFinished
        status.lastError = result.failed.isEmpty ? nil : "Не удалось записать в SMC: \(result.failed.joined(separator: ", "))"
        publishStatus()
        rearmTimer(acPowered: battery.acPowered || decision.discharge)
    }

    private func noteOverride(_ note: String) {
        let now = Date()
        log("⚠️ \(note)")
        guard now.timeIntervalSince(lastOverrideAt) > 30 * 60 else { return }   // count an episode once
        lastOverrideAt = now
        status.externalOverrides += 1
        status.lastOverrideAt = now
        status.lastOverrideNote = note
    }

    // MARK: Status file (written only when something changed, plus a 15-min heartbeat)

    private func publishStatus() {
        let now = Date()
        let changed = lastWritten.map { !$0.sameContent(as: status) } ?? true
        guard changed || now.timeIntervalSince(lastWriteAt) > 15 * 60 else { return }
        status.updatedAt = now
        do {
            try StatusStore.save(status)
            lastWritten = status
            lastWriteAt = now
            if changed { Notify.post(Constants.notifyStatusChanged) }
        } catch {
            log("Cannot write status: \(error.localizedDescription)")
        }
    }

    // MARK: Timer (safety net only)

    private func rearmTimer(acPowered: Bool) {
        let interval: TimeInterval = acPowered ? 30 : 180
        guard timer == nil || interval != timerInterval else { return }
        timerInterval = interval
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + interval, repeating: interval, leeway: .seconds(Int(interval / 5)))
        t.setEventHandler { [weak self] in
            self?.trimLogIfNeeded()
            self?.evaluate("timer")
        }
        t.resume()
        timer = t
    }

    // MARK: Event sources

    private func observeNotifications() {
        notifyTokens.append(Notify.observe(kIOPSNotifyAnyPowerSource, queue: queue) { [weak self] in
            self?.scheduleEvaluate("power")
        })
        notifyTokens.append(Notify.observe(Constants.notifyConfigChanged, queue: queue) { [weak self] in
            self?.scheduleEvaluate("config", after: 0.05)
        })
    }

    private func observeSleepWake() {
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        rootPort = IORegisterForSystemPower(refcon, &powerNotifyPort, { refcon, _, messageType, argument in
            guard let refcon else { return }
            Unmanaged<ChargeDaemon>.fromOpaque(refcon).takeUnretainedValue()
                .handlePower(messageType: messageType, argument: argument)
        }, &powerNotifier)
        guard rootPort != 0, let port = powerNotifyPort else {
            log("⚠️ IORegisterForSystemPower failed — sleep guard unavailable")
            return
        }
        IONotificationPortSetDispatchQueue(port, queue)
    }

    fileprivate func handlePower(messageType: UInt32, argument: UnsafeMutableRawPointer?) {
        switch messageType {
        case kMessageCanSystemSleep:
            IOAllowPowerChange(rootPort, Int(bitPattern: argument))

        case kMessageSystemWillSleep:
            // Last chance before the daemon is frozen: decide with the sleep guard, then allow sleep.
            enteringSleep = true
            evaluate("will-sleep", phase: .goingToSleep)
            let b = BatteryReader.snapshot()
            sleepRecord = SleepRecord(at: Date(), percent: b.percent,
                                      inhibited: applied?.inhibit ?? false, acPowered: b.acPowered)
            IOAllowPowerChange(rootPort, Int(bitPattern: argument))

        case kMessageSystemWillNotSleep:
            enteringSleep = false
            scheduleEvaluate("sleep-cancelled", after: 0)

        case kMessageSystemHasPoweredOn:
            // Full wake or DarkWake: re-assert immediately (v1 waited up to 10 s), then again a few
            // times because the reported percentage can lag right after wake.
            enteringSleep = false
            evaluate("wake")
            for delay in [5.0, 20.0, 90.0] {
                queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                    // Only right after wake: later, legitimate charging toward the limit could add 2 %.
                    if delay <= 20 { self?.checkSleepOvershoot(final: delay == 20) }
                    self?.evaluate("wake+\(Int(delay))s")
                }
            }

        default:
            break
        }
    }

    private func checkSleepOvershoot(final: Bool) {
        guard let record = sleepRecord else { return }
        let now = BatteryReader.snapshot()
        if record.acPowered, record.inhibited, now.valid, now.acPowered, now.percent >= record.percent + 2 {
            noteOverride("Во сне заряд вырос \(record.percent)% → \(now.percent)% при выключенной зарядке")
            sleepRecord = nil
        } else if final {
            sleepRecord = nil
        }
    }

    // MARK: Keep-awake assertion

    private func setKeepAwake(_ on: Bool) {
        if on, keepAwakeAssertion == 0 {
            var id: IOPMAssertionID = 0
            let rc = IOPMAssertionCreateWithName("PreventUserIdleSystemSleep" as CFString,
                                                 IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                 "ChargeRest: зарядка до лимита" as CFString, &id)
            if rc == kIOReturnSuccess { keepAwakeAssertion = id }
        } else if !on, keepAwakeAssertion != 0 {
            IOPMAssertionRelease(keepAwakeAssertion)
            keepAwakeAssertion = 0
        }
    }

    // MARK: Signals

    private func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: queue)
            source.setEventHandler { [weak self] in self?.handleSignal(sig) }
            source.resume()
            signalSources.append(source)
        }
    }

    private func handleSignal(_ sig: Int32) {
        if sig == SIGHUP {
            evaluate("SIGHUP")
            return
        }
        log("Stopping (signal \(sig))")
        // Never leave the adapter bypassed behind us. The charge inhibit is deliberately kept,
        // so a restart/update does not charge past the limit; `--reset` / uninstall clear it.
        if hardware.canDischarge { hardware.setDischarge(false) }
        setKeepAwake(false)
        status.pid = 0
        status.keepAwake = false
        status.forceDischarge = false
        try? StatusStore.save(status)
        Notify.post(Constants.notifyStatusChanged)
        exit(0)
    }

    private func trimLogIfNeeded() {
        var st = stat()
        if fstat(STDOUT_FILENO, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size > 2_000_000 {
            _ = ftruncate(STDOUT_FILENO, 0)
        }
    }
}

// MARK: - Entry point

let arguments = CommandLine.arguments

if arguments.contains("--version") {
    print(Constants.version)
    exit(0)
}

if arguments.contains("--probe") {
    let hw = ChargeHardware()
    print("inhibit keys:   \(hw.inhibitKeys.map(\.key)) → \(hw.readInhibit().map { $0 ? "on" : "off" } ?? "mixed/unknown")")
    print("discharge keys: \(hw.dischargeKeys.map(\.key)) → \(hw.readDischarge().map { $0 ? "on" : "off" } ?? "mixed/unknown")")
    for spec in ChargeHardware.inhibitCandidates + ChargeHardware.dischargeCandidates {
        if let info = hw.smc.info(spec.key), let bytes = hw.smc.read(spec.key) {
            let hex = bytes.map { String(format: "%02x", $0) }.joined()
            print("  \(spec.key) \(SMC.typeName(info.type)) size=\(info.size) writable=\(SMC.isWritable(info)) value=\(hex)")
        } else {
            print("  \(spec.key) —")
        }
    }
    exit(0)
}

if arguments.contains("--test-wake") {
    let at = Date().addingTimeInterval(3600)
    let ok = WakeScheduler.schedule(at: at)
    let listed = (IOPMCopyScheduledPowerEvents()?.takeRetainedValue() as? [[String: Any]] ?? [])
        .contains { ($0[kIOPMPowerEventAppNameKey] as? String) == "com.chargerest.daemon" }
    WakeScheduler.cancel()
    let gone = !((IOPMCopyScheduledPowerEvents()?.takeRetainedValue() as? [[String: Any]] ?? [])
        .contains { ($0[kIOPMPowerEventAppNameKey] as? String) == "com.chargerest.daemon" })
    print("schedule=\(ok) listed=\(listed) cancelled=\(gone) lidClosed=\(SystemPower.isLidClosed()) fullWake=\(SystemPower.isFullWake())")
    exit(ok && listed && gone ? 0 : 1)
}

if arguments.contains("--reset") {
    guard getuid() == 0 else {
        print("--reset requires root")
        exit(1)
    }
    let hw = ChargeHardware()
    let a = hw.setDischarge(false)
    let b = hw.setInhibit(false)
    print("[chargerestd] SMC restored to defaults \((a.changed + b.changed).joined(separator: ", "))")
    exit((a.failed + b.failed).isEmpty ? 0 : 1)
}

guard getuid() == 0 else {
    print("chargerestd must run as root (it is started by launchd)")
    exit(1)
}

ChargeDaemon().run()
