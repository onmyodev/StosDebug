//
//  DirectLockdownTunnel.swift
//  StosDebug
//
//  Builds an RSD adapter without a loopback VPN, following the transport
//  described by zhosix/ldprobe and the same CoreDeviceProxy chain SideStore
//  uses for its lockdown gateway:
//
//      direct socket (direct lockdown transport)
//          -> idevice_from_fd
//          -> lockdownd_new + start_session (classic lockdown record)
//          -> com.apple.mobile.heartbeat (kept alive on its own thread)
//          -> com.apple.internal.devicecompute.CoreDeviceProxy
//          -> core_device_proxy_create_tcp_adapter
//          -> adapter_connect(rsdPort) + rsd_handshake_new
//
//  The resulting adapter and RSD handshake are the same handles
//  `tunnel_create_rppairing` returns, so every existing RSD flow (DDI mount,
//  app listing, debug proxy and the JIT scripts) works unchanged.
//
//  A classic lockdown pairing record is required. A Remote Pairing-only
//  (rppairing) file cannot open a lockdown session, so those files keep using
//  the LocalDevVPN route.
//

import Foundation

/// Handles produced by a successful VPN-free connection.
nonisolated struct DirectLockdownTunnel: @unchecked Sendable {
    let adapter: AdapterHandle
    let handshake: RsdHandshakeHandle
    /// Must stay alive for as long as the tunnel is used.
    let heartbeat: LockdownHeartbeat?
    let source: DirectSourceCandidate
}

nonisolated enum DirectLockdownTunnelError: LocalizedError {
    case noSourceCandidates
    case invalidPairingRecord(String)
    case malformedServiceResponse(stage: String)
    case ffi(stage: String, code: Int32, subCode: Int32, message: String)
    case socket(candidate: DirectSourceCandidate, port: UInt16, underlying: DirectSocketError)

    var errorDescription: String? {
        switch self {
        case .noSourceCandidates:
            return L10n.string("No Wi-Fi or Personal Hotspot IPv4 address is available. A VPN-free direct connection needs one of those addresses (pure cellular and Airplane Mode are not enough).")
        case .invalidPairingRecord(let reason):
            return L10n.format("The classic lockdown pairing record could not be used: %@", reason)
        case .malformedServiceResponse(let stage):
            return L10n.format("The device returned an incomplete response during %@.", stage)
        case .ffi(let stage, let code, let subCode, let message):
            if subCode != 0 {
                return L10n.format("%@ failed (code %@, sub-code %@): %@", stage, String(code), String(subCode), message)
            }
            return L10n.format("%@ failed (code %@): %@", stage, String(code), message)
        case .socket(let candidate, let port, let underlying):
            return L10n.format("Could not open port %@ from %@ (%@): %@", String(port), candidate.interfaceName, candidate.ipv4, underlying.localizedDescription)
        }
    }

    /// True when no interface address is available, i.e. retrying on another
    /// candidate will not help.
    var isNoSourceCandidates: Bool {
        if case .noSourceCandidates = self { return true }
        return false
    }

    /// True when lockdownd itself rejected the pairing record (wrong device or
    /// the record is no longer trusted), so other source addresses won't help.
    var isRecordRejected: Bool {
        guard case .ffi(let stage, let code, _, let message) = self else { return false }
        guard stage.contains("lockdownd") else { return false }
        if code == 18 { return true } // IdeviceError::InvalidHostID
        let lowercased = message.lowercased()
        return lowercased.contains("invalidhostid")
            || lowercased.contains("does not have pairing file")
            || lowercased.contains("pair record")
    }
}

nonisolated enum DirectLockdownTunnelFactory {
    static let defaultSetupTimeout: TimeInterval = 15
    static let heartbeatStartupTimeout: TimeInterval = 5

    /// Tries each Wi-Fi / Personal Hotspot address in turn and returns the
    /// first working tunnel. Blocking: call from a background task.
    ///
    /// - Parameter reuseHeartbeat: an already answering heartbeat from an
    ///   existing direct tunnel. iOS keeps one heartbeat per pairing and a new
    ///   one ends the previous tunnel, so reconnects reuse the live heartbeat
    ///   instead of starting a second one. A newly created heartbeat is owned
    ///   by the returned tunnel; a reused one stays owned by its current owner.
    static func connect(
        lockdownPairingData: Data,
        reuseHeartbeat: LockdownHeartbeat? = nil,
        log: @escaping (String) -> Void = { ConnectionLog.log($0) }
    ) throws -> DirectLockdownTunnel {
        let candidates = DirectLockdownTransport.candidates()
        guard !candidates.isEmpty else {
            log("Direct lockdown: no Wi-Fi or Personal Hotspot IPv4 address found.")
            throw DirectLockdownTunnelError.noSourceCandidates
        }
        log("Direct lockdown: source candidates: \(candidates.map(\.description).joined(separator: ", "))")

        var pairingFile: OpaquePointer?
        let parseError: UnsafeMutablePointer<IdeviceFfiError>? = lockdownPairingData.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> UnsafeMutablePointer<IdeviceFfiError>? in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            return idevice_pairing_file_from_bytes(base, UInt(raw.count), &pairingFile)
        }
        if let parseError {
            throw consume(parseError, stage: "read lockdown pairing record")
        }
        guard let pairRecord = pairingFile else {
            throw DirectLockdownTunnelError.invalidPairingRecord(L10n.string("the file produced no pairing record handle"))
        }
        defer { idevice_pairing_file_free(pairRecord) }

        var lastError: DirectLockdownTunnelError?
        for candidate in candidates {
            do {
                let tunnel = try openDirectTunnel(
                    over: candidate,
                    pairRecord: pairRecord,
                    reuseHeartbeat: reuseHeartbeat,
                    log: log
                )
                log("Direct lockdown: tunnel is up over \(candidate.description) (no VPN).")
                return tunnel
            } catch let error as DirectLockdownTunnelError {
                log("Direct lockdown: \(candidate.description) failed: \(error.localizedDescription)")
                lastError = error
                if error.isRecordRejected { break }
            } catch {
                log("Direct lockdown: \(candidate.description) failed: \(error.localizedDescription)")
                lastError = .invalidPairingRecord(error.localizedDescription)
            }
        }
        throw lastError ?? DirectLockdownTunnelError.noSourceCandidates
    }

    // MARK: - Lockdown -> CoreDeviceProxy -> RSD

    private static func openDirectTunnel(
        over candidate: DirectSourceCandidate,
        pairRecord: OpaquePointer,
        reuseHeartbeat: LockdownHeartbeat?,
        log: @escaping (String) -> Void
    ) throws -> DirectLockdownTunnel {
        // Shuts down tracked sockets if any FFI handshake hangs, and closes our
        // descriptors once the setup is over (idevice works on duplicates).
        let sockets = SetupSocketGuard(timeout: defaultSetupTimeout)
        defer { sockets.closeAll() }
        var heartbeatHandedOff = false
        var heartbeat: LockdownHeartbeat?
        /// Only a heartbeat we created is stopped on failure. A reused one
        /// belongs to the tunnel that is currently in use.
        var createdHeartbeat: LockdownHeartbeat?
        defer {
            if !heartbeatHandedOff { createdHeartbeat?.stop() }
        }

        func dial(_ port: UInt16) throws -> Int32 {
            do {
                let fd = try DirectLockdownTransport.openSocket(from: candidate, port: port)
                sockets.track(fd)
                return fd
            } catch let error as DirectSocketError {
                throw DirectLockdownTunnelError.socket(candidate: candidate, port: port, underlying: error)
            }
        }

        func makeDevice(fd: Int32, label: String) throws -> OpaquePointer {
            var device: OpaquePointer?
            let error: UnsafeMutablePointer<IdeviceFfiError>? = label.withCString { cLabel in
                idevice_from_fd(fd, cLabel, &device)
            }
            if let error {
                throw consume(error, stage: "idevice_from_fd(\(label))")
            }
            guard let device else {
                throw DirectLockdownTunnelError.invalidPairingRecord(L10n.format("idevice_from_fd returned no handle for %@", label))
            }
            return device
        }

        // 1. Open a lockdown session over the direct socket.
        let lockdownFD = try dial(DirectLockdownTransport.lockdownPort)
        let lockdownDevice = try makeDevice(fd: lockdownFD, label: "lockdownd")
        var lockdownClientHandle: OpaquePointer?
        if let error = lockdownd_new(lockdownDevice, &lockdownClientHandle) {
            throw consume(error, stage: "lockdownd_new")
        }
        guard let lockdownClient = lockdownClientHandle else {
            throw DirectLockdownTunnelError.malformedServiceResponse(stage: "lockdownd_new")
        }
        defer { lockdownd_client_free(lockdownClient) }

        if let error = lockdownd_start_session(lockdownClient, pairRecord) {
            throw consume(error, stage: "lockdownd_start_session")
        }
        log("Direct lockdown: session started over \(candidate.interfaceName).")

        /// Has lockdownd start `name` and connects to the port it reports,
        /// using the same source interface and the loopback-bound socket.
        func startService(_ name: String) throws -> OpaquePointer {
            var port: UInt16 = 0
            var usesTLS = false
            let error: UnsafeMutablePointer<IdeviceFfiError>? = name.withCString { cName in
                lockdownd_start_service(lockdownClient, cName, &port, &usesTLS)
            }
            if let error {
                throw consume(error, stage: "lockdownd_start_service(\(name))")
            }
            guard port != 0 else {
                throw DirectLockdownTunnelError.malformedServiceResponse(stage: "lockdownd_start_service(\(name))")
            }
            log("Direct lockdown: \(name) -> port \(port)\(usesTLS ? " (TLS)" : "").")

            let fd = try dial(port)
            let device = try makeDevice(fd: fd, label: name)
            if usesTLS {
                if let error = idevice_start_session(device, pairRecord, false) {
                    idevice_free(device)
                    throw consume(error, stage: "idevice_start_session(\(name))")
                }
            }
            return device
        }

        // 2. Heartbeat first. iOS closes CoreDeviceProxy's tunnel seconds after
        //    the heartbeat stops, so it has to be alive before the proxy starts.
        if let reuseHeartbeat, reuseHeartbeat.isAnswering {
            heartbeat = reuseHeartbeat
            log("Direct lockdown: reusing the active heartbeat (one heartbeat per pairing).")
        } else {
            // Either there was no live heartbeat, or the reused one stopped
            // answering during setup. Start a fresh one in that case.
            heartbeat = nil
            do {
                let heartbeatDevice = try startService("com.apple.mobile.heartbeat")
                var heartbeatClientHandle: OpaquePointer?
                if let error = heartbeat_new(heartbeatDevice, &heartbeatClientHandle) {
                    throw consume(error, stage: "heartbeat_new")
                }
                guard let heartbeatClient = heartbeatClientHandle else {
                    throw DirectLockdownTunnelError.malformedServiceResponse(stage: "heartbeat_new")
                }
                let client = LockdownHeartbeat(client: heartbeatClient, label: "Lockdown heartbeat", log: log)
                createdHeartbeat = client
                heartbeat = client
                if !client.waitUntilAnswered(timeout: heartbeatStartupTimeout) {
                    log("Direct lockdown: no heartbeat Marco within \(Int(heartbeatStartupTimeout)) s; continuing anyway.")
                }
            } catch {
                // Not fatal: some iOS builds may not require the heartbeat. If
                // CoreDeviceProxy then fails, its error is what gets reported.
                log("Direct lockdown: heartbeat unavailable (\(error.localizedDescription)); continuing without it.")
                heartbeat = nil
            }
        }

        // 3. CoreDeviceProxy over the lockdown session.
        let proxyDevice = try startService("com.apple.internal.devicecompute.CoreDeviceProxy")
        var proxyHandle: OpaquePointer?
        if let error = core_device_proxy_new(proxyDevice, &proxyHandle) {
            throw consume(error, stage: "core_device_proxy_new")
        }
        guard let proxy = proxyHandle else {
            throw DirectLockdownTunnelError.malformedServiceResponse(stage: "core_device_proxy_new")
        }
        var proxyOwned = true
        defer { if proxyOwned { core_device_proxy_free(proxy) } }

        var rsdPort: UInt16 = 0
        if let error = core_device_proxy_get_server_rsd_port(proxy, &rsdPort) {
            throw consume(error, stage: "core_device_proxy_get_server_rsd_port")
        }
        guard rsdPort != 0 else {
            throw DirectLockdownTunnelError.malformedServiceResponse(stage: "core_device_proxy_get_server_rsd_port")
        }
        log("Direct lockdown: CoreDeviceProxy reports RSD port \(rsdPort).")

        var adapterHandle: OpaquePointer?
        proxyOwned = false // create_tcp_adapter consumes the proxy handle.
        if let error = core_device_proxy_create_tcp_adapter(proxy, &adapterHandle) {
            throw consume(error, stage: "core_device_proxy_create_tcp_adapter")
        }
        guard let adapter = adapterHandle else {
            throw DirectLockdownTunnelError.malformedServiceResponse(stage: "core_device_proxy_create_tcp_adapter")
        }
        var adapterOwned = true
        defer { if adapterOwned { adapter_free(adapter) } }

        var streamHandle: OpaquePointer?
        if let error = adapter_connect(adapter, rsdPort, &streamHandle) {
            throw consume(error, stage: "adapter_connect(\(rsdPort))")
        }
        guard let rsdStream = streamHandle else {
            throw DirectLockdownTunnelError.malformedServiceResponse(stage: "adapter_connect(\(rsdPort))")
        }

        var handshakeHandle: OpaquePointer?
        if let error = rsd_handshake_new(rsdStream, &handshakeHandle) {
            throw consume(error, stage: "rsd_handshake_new")
        }
        guard let handshake = handshakeHandle else {
            throw DirectLockdownTunnelError.malformedServiceResponse(stage: "rsd_handshake_new")
        }

        // Hand ownership to the caller.
        adapterOwned = false
        heartbeatHandedOff = true
        return DirectLockdownTunnel(adapter: adapter, handshake: handshake, heartbeat: heartbeat, source: candidate)
    }

    // MARK: - FFI error helpers

    private static func consume(
        _ error: UnsafeMutablePointer<IdeviceFfiError>,
        stage: String
    ) -> DirectLockdownTunnelError {
        let code = error.pointee.code
        let subCode = error.pointee.sub_code
        let rawMessage = error.pointee.message.map { String(cString: $0) } ?? "unknown error"
        idevice_error_free(error)
        return .ffi(stage: stage, code: code, subCode: subCode, message: cleanMessage(rawMessage))
    }

    /// idevice formats some errors with literal `\n` / `\"` sequences.
    private static func cleanMessage(_ message: String) -> String {
        message
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\\"", with: "\"")
    }
}

/// Shuts down tracked sockets when a handshake hangs, and closes the caller's
/// descriptors once setup has finished. idevice-ffi duplicates each fd, so the
/// duplicates are what keep the connections alive after `closeAll()`.
nonisolated private final class SetupSocketGuard {
    private let lock = NSLock()
    private var descriptors: [Int32] = []
    private var closed = false
    private let timer: DispatchSourceTimer

    init(timeout: TimeInterval) {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        self.timer = timer
        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler { [weak self] in
            self?.shutDownTrackedSockets()
        }
        timer.resume()
    }

    func track(_ fd: Int32) {
        lock.lock()
        if closed {
            lock.unlock()
            close(fd)
            return
        }
        descriptors.append(fd)
        lock.unlock()
    }

    private func shutDownTrackedSockets() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, !descriptors.isEmpty else { return }
        ConnectionLog.log("Direct lockdown: setup is taking too long; shutting down \(descriptors.count) socket(s).")
        // Shut down while holding the lock so `closeAll()` cannot close (and
        // the OS cannot reuse) a descriptor between the snapshot and shutdown.
        for fd in descriptors {
            _ = shutdown(fd, SHUT_RDWR)
        }
    }

    func closeAll() {
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        closed = true
        let snapshot = descriptors
        descriptors.removeAll()
        lock.unlock()

        timer.cancel()
        for fd in snapshot {
            close(fd)
        }
    }

    deinit {
        closeAll()
    }
}
