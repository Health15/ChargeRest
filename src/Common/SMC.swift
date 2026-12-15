import Foundation
import IOKit

/// Persistent connection to the AppleSMC user client.
/// v1 opened and closed a new connection for every single key access (~20 times per evaluation).
final class SMC {
    private var conn: io_connect_t = 0
    private var infoCache: [String: smc_key_info_t] = [:]
    private var missingKeys: Set<String> = []

    deinit { close() }

    @discardableResult
    func open() -> Bool {
        if conn != 0 { return true }
        var c: io_connect_t = 0
        guard smc_open(&c) == 0 else { return false }
        conn = c
        return true
    }

    func close() {
        if conn != 0 {
            smc_close(conn)
            conn = 0
        }
    }

    private func reset() {
        close()
        infoCache.removeAll()
        missingKeys.removeAll()
    }

    /// Key metadata, or nil if the key does not exist on this Mac.
    func info(_ key: String) -> smc_key_info_t? {
        if let cached = infoCache[key] { return cached }
        if missingKeys.contains(key) { return nil }
        guard open() else { return nil }
        var info = smc_key_info_t()
        let rc = smc_get_key_info(conn, key, &info)
        if rc == 0 {
            infoCache[key] = info
            return info
        }
        if rc > 0 { missingKeys.insert(key) }   // the SMC itself says the key does not exist
        else { reset() }                        // transport error: reconnect next time
        return nil
    }

    func read(_ key: String) -> [UInt8]? {
        for attempt in 0..<2 {
            guard var info = info(key) else { return nil }
            var buffer = [UInt8](repeating: 0, count: 32)
            let rc = smc_read_key(conn, key, &info, &buffer)
            if rc == 0 { return Array(buffer.prefix(Int(info.size))) }
            if rc < 0 && attempt == 0 { reset(); continue }
            return nil
        }
        return nil
    }

    /// Returns 0 on success, an SMC result code (>0) or a transport error (<0).
    @discardableResult
    func write(_ key: String, _ bytes: [UInt8]) -> Int32 {
        guard var info = info(key) else { return -10 }
        let rc = smc_write_key(conn, key, &info, bytes, UInt32(bytes.count))
        if rc < 0 { reset() }
        return rc
    }

    /// Apple Silicon SMC stores numbers little-endian.
    func float(_ key: String) -> Double? {
        guard let b = read(key), b.count == 4 else { return nil }
        let bits = UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
        return Double(Float(bitPattern: bits))
    }

    func int16(_ key: String) -> Int? {
        guard let b = read(key), b.count == 2 else { return nil }
        return Int(Int16(bitPattern: UInt16(b[0]) | UInt16(b[1]) << 8))
    }

    func uint16(_ key: String) -> Int? {
        guard let b = read(key), b.count == 2 else { return nil }
        return Int(UInt16(b[0]) | UInt16(b[1]) << 8)
    }

    static func isWritable(_ info: smc_key_info_t) -> Bool {
        info.attributes & 0x40 != 0
    }

    static func typeName(_ type: UInt32) -> String {
        let scalars = [24, 16, 8, 0].map { UnicodeScalar(UInt8((type >> UInt32($0)) & 0xff)) }
        return String(String.UnicodeScalarView(scalars))
    }
}
