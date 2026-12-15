import Foundation

enum Constants {
    static let appName = "ChargeRest"
    static let version = "2.1.0"
    static let bundleID = "com.chargerest.app"
    static let daemonLabel = "com.chargerest.daemon"
    static let daemonProcessName = "chargerestd"

    // Root-owned, NOT world-writable: the daemon binary that runs as root lives here.
    static let supportDir = "/Library/Application Support/ChargeRest"
    // Writable by administrators; the daemon only reads it.
    static let configDir = supportDir + "/Config"
    static let configPath = configDir + "/config.json"
    static let statusPath = supportDir + "/status.json"
    static let daemonPath = supportDir + "/chargerestd"
    static let logPath = supportDir + "/daemon.log"
    static let daemonPlistPath = "/Library/LaunchDaemons/com.chargerest.daemon.plist"
    static let cliInstallPath = "/usr/local/bin/chargerest"
    static let installedAppPath = "/Applications/ChargeRest.app"

    // Darwin (libnotify) notifications.
    static let notifyConfigChanged = "com.chargerest.config-changed"
    static let notifyStatusChanged = "com.chargerest.status-changed"

    // Previous name of the project (ChargeLimit): the installer migrates and removes it.
    static let legacyLaunchAgentName = "com.chargelimit.app.plist"

    static let minLimit = 50
    static let maxLimit = 100
    static let defaultLimit = 80
    static let presets = [80, 85, 90, 95, 100]
    static let hysteresisRange = 1...10
    /// A "charge to 100% once" request that has not finished after this long is dropped.
    static let boostTimeout: TimeInterval = 12 * 3600
}
