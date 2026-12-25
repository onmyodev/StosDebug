//
//  ConnectionLog.swift
//  StosDebug
//
//  Small append-only log for the transport layer. Device testing of a
//  VPN-free connection is hard to observe otherwise; the log is written to
//  Documents (visible through Files because UIFileSharingEnabled is on) and
//  also printed to the Xcode console.
//

import Foundation

nonisolated enum ConnectionLog {
    private static let lock = NSLock()
    private static let maxBytes = 256 * 1024

    private static let fileURL: URL = {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return documents.appendingPathComponent("stosdebug_connection.log", isDirectory: false)
    }()

    /// Created lazily and only touched while `lock` is held.
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    /// Appends one line to the log. Safe to call from any thread.
    static func log(_ message: String) {
        print("[StosDebug] \(message)")

        lock.lock()
        defer { lock.unlock() }

        let line = "[\(formatter.string(from: Date()))] \(message)\n"
        let url = fileURL
        do {
            let data = Data(line.utf8)
            if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
               let size = attributes[.size] as? NSNumber,
               size.intValue > maxBytes {
                try? Data().write(to: url, options: .atomic)
            }
            if FileManager.default.fileExists(atPath: url.path),
               let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } else {
                try data.write(to: url, options: .atomic)
            }
        } catch {
            // Logging must never break the connection path.
        }
    }
}
