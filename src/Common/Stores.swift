import Foundation
import notify

// MARK: - Files

enum SafeFile {
    /// Reads a small regular file without following symlinks (the config directory is writable
    /// by administrators, the reader may be root).
    static func read(_ path: String, maxBytes: Int = 256 * 1024) -> Data? {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size > 0, st.st_size <= off_t(maxBytes) else { return nil }

        let size = Int(st.st_size)
        var data = Data(count: size)
        let n = data.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, size) }
        return n == size ? data : nil
    }

    static func modificationDate(_ path: String) -> Date? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
    }
}

enum ConfigStore {
    static func load() -> ChargeConfig? {
        guard let data = SafeFile.read(Constants.configPath, maxBytes: 64 * 1024) else { return nil }
        return try? JSONCoding.decoder().decode(ChargeConfig.self, from: data)
    }

    static func save(_ config: ChargeConfig) throws {
        let data = try JSONCoding.encoder().encode(config.sanitized())
        try data.write(to: URL(fileURLWithPath: Constants.configPath), options: .atomic)
        chmod(Constants.configPath, 0o664)
        Notify.post(Constants.notifyConfigChanged)
    }

    static var isWritable: Bool {
        FileManager.default.isWritableFile(atPath: Constants.configDir)
    }
}

enum StatusStore {
    static func load() -> DaemonStatus? {
        guard let data = SafeFile.read(Constants.statusPath) else { return nil }
        return try? JSONCoding.decoder().decode(DaemonStatus.self, from: data)
    }

    /// Daemon only (root).
    static func save(_ status: DaemonStatus) throws {
        let data = try JSONCoding.encoder().encode(status)
        try data.write(to: URL(fileURLWithPath: Constants.statusPath), options: .atomic)
        chmod(Constants.statusPath, 0o644)
    }
}

// MARK: - Darwin notifications

enum Notify {
    static func post(_ name: String) {
        notify_post(name)
    }

    /// Registers a handler that runs on `queue`. Returns the token (keep it to cancel).
    @discardableResult
    static func observe(_ name: String, queue: DispatchQueue, handler: @escaping () -> Void) -> Int32 {
        var token: Int32 = 0
        notify_register_dispatch(name, &token, queue) { _ in handler() }
        return token
    }

    static func cancel(_ token: Int32) {
        notify_cancel(token)
    }
}

// MARK: - Daemon liveness (no polling of launchctl, no subprocesses)

enum DaemonProbe {
    static func isAlive(pid: Int32) -> Bool {
        guard pid > 1 else { return false }
        // The daemon runs as root: kill(pid, 0) from a user process fails with EPERM when it exists.
        if kill(pid, 0) != 0 && errno != EPERM { return false }
        // Guard against PID reuse. proc_name() is denied for root processes; sysctl (what `ps` uses) is not.
        if let name = processName(pid) { return name == Constants.daemonProcessName }
        return true
    }

    static func processName(_ pid: Int32) -> String? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return withUnsafeBytes(of: &info.kp_proc.p_comm) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    static var isInstalled: Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: Constants.daemonPlistPath) && fm.fileExists(atPath: Constants.daemonPath)
    }
}
