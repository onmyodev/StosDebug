//
//  LockdownHeartbeat.swift
//  StosDebug
//
//  Answers `com.apple.mobile.heartbeat` for a direct lockdown connection.
//
//  When an app reaches lockdownd through a host-like path (a loopback VPN
//  peer, or the VPN-free direct transport), iOS expects the host to answer
//  its heartbeat: a "Marco" roughly every 10 seconds, each answered with a
//  "Polo". While none is answering, iOS closes the services that host started
//  (CoreDeviceProxy finishes its TLS handshake and then hangs up, and an open
//  tunnel closes 6–9 seconds after its heartbeat stops).
//
//  SideStore's minimuxer and SideInstaller both keep a heartbeat client alive
//  for the lifetime of such a tunnel. This is the same protocol implemented
//  over idevice-ffi's `heartbeat_get_marco` / `heartbeat_send_polo`.
//
//  iOS keeps one heartbeat per pairing, so this object must stay alive for as
//  long as the direct tunnel built under it is in use.
//

import Foundation

nonisolated final class LockdownHeartbeat: @unchecked Sendable {
    /// idevice's `IdeviceError::Heartbeat` category.
    private static let heartbeatErrorCode: Int32 = 100
    /// Heartbeat sub-code: the device is going to sleep.
    private static let sleepyTimeSubCode: Int32 = 1

    private let client: HeartbeatClientHandle
    private let label: String
    private let log: (String) -> Void
    private let condition = NSCondition()

    private var answeredCount = 0
    private var ended = false
    private var stopRequested = false
    private var onEnded: (@Sendable (String) -> Void)?

    /// Takes ownership of `client` (created with `heartbeat_new`) and starts
    /// answering on a dedicated thread.
    init(
        client: HeartbeatClientHandle,
        label: String = "Lockdown heartbeat",
        log: @escaping (String) -> Void = { ConnectionLog.log($0) }
    ) {
        self.client = client
        self.label = label
        self.log = log

        let thread = Thread { [self] in
            run()
        }
        thread.name = "com.stossy11.stosdebug.heartbeat"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// True once at least one Marco has been answered and the heartbeat is
    /// still alive.
    var isAnswering: Bool {
        condition.lock()
        defer { condition.unlock() }
        return answeredCount > 0 && !ended && !stopRequested
    }

    /// Waits up to `timeout` for the first Marco/Polo exchange. Returns false
    /// if none arrived or the heartbeat ended first.
    @discardableResult
    func waitUntilAnswered(timeout: TimeInterval) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        condition.lock()
        defer { condition.unlock() }
        while answeredCount == 0 && !ended && !stopRequested {
            if !condition.wait(until: deadline) { break }
        }
        return answeredCount > 0
    }

    /// Asks the heartbeat thread to stop. The thread notices at the next Marco
    /// (at most roughly 10–15 seconds later) and frees its FFI client then.
    func stop() {
        condition.lock()
        stopRequested = true
        condition.broadcast()
        condition.unlock()
    }

    /// Called on the heartbeat thread if the heartbeat stops unexpectedly
    /// (not because `stop()` was requested). Used to trigger a tunnel restart
    /// when the underlying connection dies after a network change.
    func setOnEnded(_ handler: @escaping @Sendable (String) -> Void) {
        condition.lock()
        onEnded = handler
        condition.unlock()
    }

    private var isStopped: Bool {
        condition.lock()
        defer { condition.unlock() }
        return stopRequested
    }

    private func run() {
        var endReason = "the heartbeat connection ended unexpectedly"
        defer {
            heartbeat_client_free(client)
            condition.lock()
            ended = true
            let stopped = stopRequested
            let handler = onEnded
            condition.broadcast()
            condition.unlock()
            if !stopped {
                handler?(endReason)
            }
        }

        // How long to wait for the next Marco: what iOS asked for, plus slack.
        var wait: UInt64 = 15

        while !isStopped {
            var interval: UInt64 = 0
            let marcoError = heartbeat_get_marco(client, wait, &interval)
            if let error = marcoError {
                let code = error.pointee.code
                let subCode = error.pointee.sub_code
                let message = error.pointee.message.map { String(cString: $0) } ?? "unknown error"
                idevice_error_free(error)

                if isStopped { return }

                if code == Self.heartbeatErrorCode {
                    if subCode == Self.sleepyTimeSubCode {
                        // SleepyTime is not a closed connection: iOS may still
                        // send a Marco after waking. Keep answering, like the
                        // reference implementation does for every code-100
                        // sub-code; only a real error ends the heartbeat.
                        log("\(label): the device is going to sleep; waiting for the next Marco.")
                        continue
                    }
                    // HeartbeatTimeout: a late Marco does not end the heartbeat.
                    continue
                }

                log("\(label) ended: [\(code)/\(subCode)] \(message)")
                endReason = "[\(code)/\(subCode)] \(message)"
                return
            }

            if isStopped { return }

            if let error = heartbeat_send_polo(client) {
                let code = error.pointee.code
                let subCode = error.pointee.sub_code
                let message = error.pointee.message.map { String(cString: $0) } ?? "unknown error"
                idevice_error_free(error)

                if isStopped { return }
                log("\(label): sending Polo failed: [\(code)/\(subCode)] \(message)")
                endReason = "sending Polo failed: [\(code)/\(subCode)] \(message)"
                return
            }

            wait = max(interval, 1) + 5

            condition.lock()
            answeredCount += 1
            let isFirst = answeredCount == 1
            condition.broadcast()
            condition.unlock()

            if isFirst {
                log("\(label) answered (the device asks every \(interval) s).")
            }
        }
    }
}
