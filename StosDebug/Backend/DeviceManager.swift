//
//  idevicemanager.swift
//  StosDebug
//
//  Created by Stossy11 on 27/3/2026.
//

import Foundation
import SwiftUI
import Combine
import Network
import BackgroundTasks

typealias RpPairingFileHandle = OpaquePointer
typealias IdeviceProviderHandle = OpaquePointer
typealias HeartbeatClientHandle = OpaquePointer
typealias LockdowndClientHandle = OpaquePointer
typealias ImageMounterHandle = OpaquePointer
typealias CoreDeviceProxyHandle = OpaquePointer
typealias AdapterHandle = OpaquePointer
typealias AdapterStreamHandle = OpaquePointer
typealias RsdHandshakeHandle = OpaquePointer
typealias RemoteServerHandle = OpaquePointer
typealias AppServerHandle = OpaquePointer
typealias DebugProxyHandle = OpaquePointer
typealias ProcessControlHandle = OpaquePointer
typealias InstallationProxyClientHandle = OpaquePointer
typealias SpringBoardServicesClientHandle = OpaquePointer
typealias MounterClientHandle = OpaquePointer

nonisolated final class HealthProbeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if finished { return false }
        finished = true
        return true
    }
}

nonisolated private func probeTunnelHealth(adapter: AdapterHandle, handshake: RsdHandshakeHandle) -> Bool {
    var lockdownClient: LockdowndClientHandle?
    if let error = lockdownd_connect_rsd(adapter, handshake, &lockdownClient) {
        idevice_error_free(error)
        return false
    }
    guard let lockdownClient else { return false }
    defer { lockdownd_client_free(lockdownClient) }
    var value: plist_t?
    if let error = lockdownd_get_value(lockdownClient, "ProductVersion", nil, &value) {
        idevice_error_free(error)
        return false
    }
    if let value { plist_free(value) }
    return true
}

nonisolated enum TunnelHealthProbeOutcome: Sendable {
    case healthy
    case failed
    case timedOut
}

/// One in-flight liveness probe. Multiple `checkTunnelHealth` calls for the
/// same connection share this probe, so a timed-out-but-still-running FFI call
/// is never duplicated and its late result can still be observed.
nonisolated final class TunnelHealthProbe: @unchecked Sendable {
    let connectionID: UUID
    private let lock = NSLock()
    private var result: Bool?
    private var waiters: [UUID: @Sendable (Bool) -> Void] = [:]

    init(connectionID: UUID) {
        self.connectionID = connectionID
    }

    func addWaiter(_ id: UUID, _ handler: @escaping @Sendable (Bool) -> Void) {
        lock.lock()
        if let result {
            lock.unlock()
            handler(result)
        } else {
            waiters[id] = handler
            lock.unlock()
        }
    }

    func removeWaiter(_ id: UUID) {
        lock.lock()
        waiters.removeValue(forKey: id)
        lock.unlock()
    }

    func finish(_ value: Bool) {
        lock.lock()
        if result != nil {
            lock.unlock()
            return
        }
        result = value
        let handlers = Array(waiters.values)
        waiters.removeAll()
        lock.unlock()
        for handler in handlers {
            handler(value)
        }
    }
}

final class DeviceManager: ObservableObject {
    static let shared = DeviceManager()
    private init() {}
    
    public var jsViewModel: RunJSViewModel?
    let fileManager = FileManager.default
    
    var pairingFileURL = URL.documentsDirectory.appendingPathComponent("pairingFile.plist")
    
    let pairingFileURL1 = URL.documentsDirectory.appendingPathComponent("pairingFile.plist")
    let pairingFileURL2 = URL.documentsDirectory.appendingPathComponent("ios_pairing_file.plist")
    
    var adapter: AdapterHandle?
    var handshake: RsdHandshakeHandle?
    
    /// Keeps the lockdown heartbeat answering for as long as a direct tunnel is
    /// in use (iOS closes CoreDeviceProxy's tunnel seconds after it stops).
    private var lockdownHeartbeat: LockdownHeartbeat?
    
    /// How the current tunnel was established, shown in Settings.
    @Published var connectionRoute: TunnelRoute?
    @Published var connectionDetail: String = ""
    /// A new identity for every successful tunnel; views reload app lists and
    /// DDI state is checked per connection.
    @Published private(set) var connectionID: UUID?
    @Published private(set) var isTunnelConnecting = false
    private(set) var tunnelDesired = false
    
    private struct ConnectionRequest {
        let forceFresh: Bool
        let automatic: Bool
        let reason: String
        let continuation: CheckedContinuation<Result<Void, Error>, Never>
    }
    private var connectionQueue: [ConnectionRequest] = []
    private var connectionWorker: Task<Void, Never>?
    private var activeConnectionRequest: ConnectionRequest?
    private var pendingRestartEnqueue = false
    private var lastConnectionResult: Result<Void, Error>?
    private var reconnectRetryCount = 0
    private var reconnectRetryTask: Task<Void, Never>?
    private var healthProbe: TunnelHealthProbe?
    private var healthProbeConnectionID: UUID?
    
    @Published var isMounted: DeviceError = .none
    @Published var isMounting: DeviceError = .none
    private var ddiTask: Task<Void, Never>?
    private var ddiOperationID: UUID?
    private var ddiOperationConnectionID: UUID?
    private var ddiMountedConnectionID: UUID?
    private var ddiPendingAutoMount = false
    
    // MARK: - Developer Disk Image
    
    private enum DDIOperation {
        case check(mountIfNeeded: Bool)
        case mount
    }
    
    /// Manually mounts (or checks) the DDI, e.g. from Settings → Mount DDI.
    func runMountDDI(_ check: Bool = false) {
        if check && isMounted == .success {
            return
        }
        startDDIOperation(.mount)
    }
    
    /// Checks whether the correct DDI is mounted; optionally mounts it from the
    /// persistent cache. Called after every tunnel connection.
    func runCheckMounted(mountIfNeeded: Bool = false) {
        startDDIOperation(.check(mountIfNeeded: mountIfNeeded))
    }
    
    private func startDDIOperation(_ operation: DDIOperation) {
        guard let adapter, let handshake, let connectionID else {
            if case .check = operation {
                isMounted = .none
                isMounting = .none
            } else {
                let message = L10n.string("Tunnel is not connected.")
                isMounted = .failure(issue: message)
                isMounting = .failure(issue: message)
            }
            return
        }
        
        if ddiTask != nil, ddiOperationConnectionID == connectionID {
            switch operation {
            case .mount:
                ddiPendingAutoMount = true
            case .check(let mountIfNeeded) where mountIfNeeded:
                ddiPendingAutoMount = true
            default:
                break
            }
            return
        }
        if ddiTask != nil {
            // A previous connection's operation is still blocked on a dead RSD
            // socket. Let the new connection's operation run instead; the old
            // task checks its operation ID before touching any state.
            ConnectionLog.log("DDI: superseding an operation from a previous connection.")
        }

        if case .check = operation, isMounted == .success, ddiMountedConnectionID == connectionID {
            return
        }
        
        switch operation {
        case .check:
            isMounted = .loading
            isMounting = .loading
        case .mount:
            isMounting = .loading
        }
        
        let operationID = UUID()
        ddiOperationID = operationID
        ddiOperationConnectionID = connectionID
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performDDIOperation(
                operation,
                adapter: adapter,
                handshake: handshake,
                connectionID: connectionID,
                operationID: operationID
            )
        }
        ddiTask = task
    }
    
    private func performDDIOperation(
        _ operation: DDIOperation,
        adapter: AdapterHandle,
        handshake: RsdHandshakeHandle,
        connectionID: UUID,
        operationID: UUID
    ) async {
        let mountIfNeeded: Bool
        switch operation {
        case .check(let shouldMount):
            mountIfNeeded = shouldMount
        case .mount:
            mountIfNeeded = true
        }
        
        guard isCurrentDDIOperation(operationID, connectionID: connectionID) else {
            finishDDIOperation(connectionID: connectionID, operationID: operationID)
            return
        }
        
        do {
            let variant = try await Task.detached(priority: .utility) {
                try DDIBridge.resolveVariant(adapter: adapter, handshake: handshake)
            }.value
            guard isCurrentDDIOperation(operationID, connectionID: connectionID) else {
                finishDDIOperation(connectionID: connectionID, operationID: operationID)
                return
            }
            ConnectionLog.log("DDI: target \(variant.rawValue) (\(variant.usesCryptex ? "cryptex" : "personalized")).")
            
            let mounted = try await Task.detached(priority: .utility) {
                try DDIBridge.isMounted(variant: variant, adapter: adapter, handshake: handshake)
            }.value
            guard isCurrentDDIOperation(operationID, connectionID: connectionID) else {
                finishDDIOperation(connectionID: connectionID, operationID: operationID)
                return
            }
            
            if mounted {
                self.isMounted = .success
                self.isMounting = .success
                self.ddiMountedConnectionID = connectionID
                finishDDIOperation(connectionID: connectionID, operationID: operationID)
                return
            }
            
            self.isMounted = .notMounted
            guard mountIfNeeded else {
                self.isMounting = .none
                finishDDIOperation(connectionID: connectionID, operationID: operationID)
                return
            }
            
            if case .check = operation {
                self.isMounted = .loading
            }
            self.isMounting = .loading
            
            let directory = try await DeveloperDiskImageStore.shared.withFiles(for: variant)
            guard isCurrentDDIOperation(operationID, connectionID: connectionID) else {
                finishDDIOperation(connectionID: connectionID, operationID: operationID)
                return
            }
            
            do {
                try await Task.detached(priority: .utility) {
                    try DDIBridge.mount(
                        variant: variant,
                        directory: directory,
                        adapter: adapter,
                        handshake: handshake
                    )
                }.value
            } catch {
                // A mount can report an error after the image was actually
                // installed; verify the device state before failing.
                let nowMounted = (try? await Task.detached(priority: .utility) {
                    try DDIBridge.isMounted(variant: variant, adapter: adapter, handshake: handshake)
                }.value) ?? false
                guard nowMounted else { throw error }
            }
            
            guard isCurrentDDIOperation(operationID, connectionID: connectionID) else {
                finishDDIOperation(connectionID: connectionID, operationID: operationID)
                return
            }
            self.isMounted = .success
            self.isMounting = .success
            self.ddiMountedConnectionID = connectionID
            ConnectionLog.log("DDI: \(variant.rawValue) mounted successfully.")
            finishDDIOperation(connectionID: connectionID, operationID: operationID)
        } catch {
            guard isCurrentDDIOperation(operationID, connectionID: connectionID) else {
                finishDDIOperation(connectionID: connectionID, operationID: operationID)
                return
            }
            let message = error.localizedDescription
            ConnectionLog.log("DDI: failed: \(message)")
            self.isMounting = .failure(issue: message)
            self.isMounted = .failure(issue: message)
            finishDDIOperation(connectionID: connectionID, operationID: operationID)
        }
    }
    
    private func isCurrentDDIOperation(_ operationID: UUID, connectionID: UUID) -> Bool {
        ddiOperationID == operationID && self.connectionID == connectionID
    }
    
    private func finishDDIOperation(connectionID: UUID, operationID: UUID) {
        guard ddiOperationID == operationID else { return }
        ddiTask = nil
        ddiOperationID = nil
        ddiOperationConnectionID = nil
        if ddiPendingAutoMount || (connectionID != self.connectionID && self.connectionID != nil) {
            ddiPendingAutoMount = false
            runCheckMounted(mountIfNeeded: true)
        }
    }
    
    private func resetDDIStateForNewConnection() {
        isMounted = .none
        isMounting = .none
        ddiMountedConnectionID = nil
        ddiPendingAutoMount = false
    }
    
    /// Human-readable description of the current transport for Settings.
    var connectionStatusText: String {
        if isTunnelConnecting {
            return connectionRoute == nil ? L10n.string("Connecting…") : L10n.string("Reconnecting…")
        }
        guard let connectionRoute else { return L10n.string("Not connected") }
        return connectionDetail.isEmpty
            ? connectionRoute.displayName
            : "\(connectionRoute.displayName) — \(connectionDetail)"
    }
    
    // MARK: - Connection setup
    
    private func resolvePairingFileURL() {
        if !fileManager.fileExists(atPath: pairingFileURL1.path)
            && fileManager.fileExists(atPath: pairingFileURL2.path) {
            pairingFileURL = pairingFileURL2
        }
    }
    
    /// The order in which the formats present in a pairing file are tried.
    ///
    /// A classic lockdown record enables the VPN-free direct transport, so it
    /// is preferred unless the user explicitly asked for LocalDevVPN. Combined
    /// files can fall back to the Remote Pairing route on any direct failure.
    private func routeOrder(for record: PairingRecord) -> [PairingRecordFormat] {
        let preferLocalVPN = UserDefaults.standard.bool(forKey: "preferLocalDevVPN")
        switch (record.supportsDirectNoVPN, record.supportsRemotePairing) {
        case (true, true):
            return preferLocalVPN ? [.remotePairing, .lockdown] : [.lockdown, .remotePairing]
        case (true, false):
            return [.lockdown]
        case (false, true):
            return [.remotePairing]
        default:
            return []
        }
    }
    
    /// Connects to the device (manual start / Retry from the UI).
    ///
    /// A pairing file that contains a classic lockdown record is tried through
    /// the VPN-free direct transport first (unless "Prefer LocalDevVPN" is on).
    /// Remote Pairing records use the original LocalDevVPN tunnel
    /// (`tunnel_create_rppairing` to 10.7.0.1:49152).
    ///
    /// - Parameter forceFresh: explicit Retry/Restart actions rebuild the
    ///   tunnel with new source candidates and a fresh heartbeat instead of
    ///   reusing the current one. This is what repairs a tunnel after a network
    ///   change when the old heartbeat still looks alive but is actually stale.
    @MainActor
    func setupTunnel(forceFresh: Bool = false) async throws {
        tunnelDesired = true
        reconnectRetryTask?.cancel()
        reconnectRetryTask = nil

        if !forceFresh, connectionWorker != nil {
            // Join the connection attempt(s) already queued or in flight
            // instead of adding a redundant reconnect. If that join fails, any
            // automatic retry it scheduled is left untouched.
            var joinedResult: Result<Void, Error>?
            while let worker = connectionWorker {
                await worker.value
                joinedResult = lastConnectionResult
            }
            if let joinedResult {
                try joinedResult.get()
                return
            }
        }

        let result = await enqueueConnection(
            forceFresh: forceFresh,
            automatic: false,
            reason: forceFresh ? "manual restart" : "manual start"
        )
        try result.get()
    }

    /// Requests a fresh tunnel after a network change, foreground return,
    /// failed health check or a heartbeat that ended unexpectedly. The request
    /// is retried with backoff while the tunnel is still wanted.
    @MainActor
    func restartTunnel(reason: String) {
        tunnelDesired = true
        reconnectRetryCount = 0
        reconnectRetryTask?.cancel()
        reconnectRetryTask = nil
        ConnectionLog.log("Tunnel restart requested: \(reason)")

        let hasQueuedAutomaticRestart = connectionQueue.contains { $0.forceFresh && $0.automatic }
        let hasActiveAutomaticRestart = activeConnectionRequest?.forceFresh == true
            && activeConnectionRequest?.automatic == true
        if pendingRestartEnqueue || hasQueuedAutomaticRestart || hasActiveAutomaticRestart {
            ConnectionLog.log("Tunnel restart already queued or running; skipping duplicate.")
            return
        }
        // Enqueue synchronously relative to other restart requests by marking
        // the pending flag here; the actual enqueue happens on the main actor.
        pendingRestartEnqueue = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.pendingRestartEnqueue = false
            if self.connectionQueue.contains(where: { $0.forceFresh && $0.automatic })
                || (self.activeConnectionRequest?.forceFresh == true
                    && self.activeConnectionRequest?.automatic == true) {
                return
            }
            _ = await self.enqueueConnection(forceFresh: true, automatic: true, reason: reason)
        }
    }

    @MainActor
    private func enqueueConnection(
        forceFresh: Bool,
        automatic: Bool,
        reason: String
    ) async -> Result<Void, Error> {
        tunnelDesired = true
        return await withCheckedContinuation { continuation in
            connectionQueue.append(
                ConnectionRequest(
                    forceFresh: forceFresh,
                    automatic: automatic,
                    reason: reason,
                    continuation: continuation
                )
            )
            if connectionWorker == nil {
                startConnectionWorker()
            }
        }
    }

    private func startConnectionWorker() {
        isTunnelConnecting = true
        let worker = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runConnectionQueue()
        }
        connectionWorker = worker
    }

    /// The only place that runs `performSetup`. Requests are queued so a
    /// second Retry/Restart call can never run a connection attempt alongside
    /// the first one.
    private func runConnectionQueue() async {
        var sawAutomaticFailure = false
        var lastRequestFailedWithNoTunnel = false
        while !connectionQueue.isEmpty {
            let request = connectionQueue.removeFirst()
            activeConnectionRequest = request
            ConnectionLog.log("Tunnel attempt: \(request.reason)\(request.forceFresh ? " (fresh)" : "").")

            let result: Result<Void, Error>
            do {
                try await performSetup(forceFresh: request.forceFresh)
                result = .success(())
            } catch {
                result = .failure(error)
            }

            switch result {
            case .success:
                reconnectRetryCount = 0
                reconnectRetryTask?.cancel()
                reconnectRetryTask = nil
                sawAutomaticFailure = false
                lastRequestFailedWithNoTunnel = false
            case .failure(let error):
                ConnectionLog.log("Tunnel \(request.forceFresh ? "reconnect" : "connection") failed: \(error.localizedDescription)")
                if connectionRoute == nil {
                    resetDDIStateForNewConnection()
                    isMounted = .failure(issue: error.localizedDescription)
                    lastRequestFailedWithNoTunnel = true
                } else {
                    lastRequestFailedWithNoTunnel = false
                }
                if request.automatic {
                    sawAutomaticFailure = true
                }
            }

            lastConnectionResult = result
            activeConnectionRequest = nil
            request.continuation.resume(returning: result)
        }

        isTunnelConnecting = false
        connectionWorker = nil

        if sawAutomaticFailure, tunnelDesired, adapter == nil, connectionID == nil {
            scheduleReconnectRetry()
        } else if lastRequestFailedWithNoTunnel, connectionRoute == nil {
            TunnelKeepAlive.shared.tunnelDidDisconnect()
        }
    }

    private func scheduleReconnectRetry() {
        guard connectionWorker == nil,
              connectionQueue.isEmpty,
              tunnelDesired,
              adapter == nil,
              connectionID == nil else { return }
        if reconnectRetryCount >= 5 {
            ConnectionLog.log("Auto-reconnect: giving up after 5 attempts; waiting for the next network or foreground change.")
            reconnectRetryCount = 0
            TunnelKeepAlive.shared.tunnelDidDisconnect()
            return
        }

        let delay = min(2.0 * pow(2.0, Double(reconnectRetryCount)), 30.0)
        reconnectRetryCount += 1
        reconnectRetryTask?.cancel()
        reconnectRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            guard let self,
                  self.tunnelDesired,
                  self.adapter == nil,
                  self.connectionWorker == nil,
                  self.connectionQueue.isEmpty else { return }
            ConnectionLog.log("Auto-reconnect: retrying after \(Int(delay)) s (attempt \(self.reconnectRetryCount)).")
            _ = await self.enqueueConnection(
                forceFresh: true,
                automatic: true,
                reason: "automatic retry \(self.reconnectRetryCount)"
            )
        }
    }

    @MainActor
    private func performSetup(forceFresh: Bool) async throws {
        resolvePairingFileURL()
        if let cPath = strdup(URL.documentsDirectory.appendingPathComponent("idevice_log.txt").path) {
            idevice_init_logger(Debug, Debug, cPath)
            free(cPath)
        }
        
        guard fileManager.fileExists(atPath: pairingFileURL.path) else {
            throw L10n.string("No pairing file found. Import a pairing file in Settings first.")
        }
        
        let record: PairingRecord
        do {
            record = try PairingRecord.load(from: pairingFileURL)
        } catch {
            throw L10n.format("Pairing file error: %@", error.localizedDescription)
        }
        ConnectionLog.log("Pairing file \(pairingFileURL.lastPathComponent): \(record.formatSummary)")
        
        let order = routeOrder(for: record)
        guard !order.isEmpty else {
            throw L10n.format("Unrecognized pairing file: %@.", pairingFileURL.lastPathComponent)
        }
        
        // A direct reconnect reuses the live heartbeat: iOS keeps one
        // heartbeat per pairing and a new one would end the tunnel currently in
        // use. Reuse also lets a failed reconnect leave the existing tunnel
        // alone instead of tearing it down.
        let previousRoute = connectionRoute
        let previousHeartbeat = lockdownHeartbeat
        let heartbeatToReuse: LockdownHeartbeat?

        if forceFresh {
            // The network changed or the old tunnel is known to be dead: do
            // not reuse a possibly stale heartbeat and mark the old connection
            // unusable before trying the new route.
            ConnectionLog.log("Fresh reconnect: dropping previous tunnel state.")
            lockdownHeartbeat = nil
            previousHeartbeat?.stop()
            adapter = nil
            handshake = nil
            connectionRoute = nil
            connectionDetail = ""
            connectionID = nil
            resetDDIStateForNewConnection()
            heartbeatToReuse = nil
        } else {
            heartbeatToReuse = previousHeartbeat?.isAnswering == true
                ? previousHeartbeat
                : nil
        }
        
        var failures: [(format: PairingRecordFormat, error: Error)] = []
        for format in order {
            do {
                switch format {
                case .lockdown:
                    guard let data = record.data(for: .lockdown) else {
                        throw L10n.string("Could not prepare the classic lockdown pairing record.")
                    }
                    let tunnel = try await Task.detached(priority: .userInitiated) {
                        try DirectLockdownTunnelFactory.connect(
                            lockdownPairingData: data,
                            reuseHeartbeat: heartbeatToReuse
                        )
                    }.value
                    installTunnel(
                        adapter: tunnel.adapter,
                        handshake: tunnel.handshake,
                        heartbeat: tunnel.heartbeat,
                        route: .directNoVPN,
                        detail: tunnel.source.description
                    )
                case .remotePairing:
                    guard let data = record.data(for: .remotePairing) else {
                        throw L10n.string("Could not prepare the Remote Pairing record.")
                    }
                    let (newAdapter, newHandshake) = try await connectRemotePairingTunnel(pairingData: data)
                    installTunnel(
                        adapter: newAdapter,
                        handshake: newHandshake,
                        heartbeat: nil,
                        route: .localDevVPN,
                        detail: "10.7.0.1:49152"
                    )
                }
                return
            } catch {
                ConnectionLog.log("\(format.displayName) route failed: \(error.localizedDescription)")
                failures.append((format, error))
            }
        }
        
        // If the old direct tunnel's heartbeat was already gone (or a failed
        // attempt replaced it), its adapter/handshake can no longer work. Stop
        // claiming to be connected; the handles themselves are left alone
        // because an in-flight JIT session may still hold local copies.
        if !forceFresh,
           previousRoute == .directNoVPN,
           previousHeartbeat?.isAnswering != true,
           connectionRoute == .directNoVPN,
           lockdownHeartbeat === previousHeartbeat {
            lockdownHeartbeat = nil
            previousHeartbeat?.stop()
            adapter = nil
            handshake = nil
            connectionRoute = nil
            connectionDetail = ""
            connectionID = nil
            resetDDIStateForNewConnection()
            ConnectionLog.log("Cleared stale direct connection state after a failed reconnect.")
        }
        
        throw connectionFailureMessage(failures: failures, record: record)
    }
    
    /// Original StosDebug route: Remote Pairing over the LocalDevVPN loopback.
    private func connectRemotePairingTunnel(pairingData: Data) async throws -> (AdapterHandle, RsdHandshakeHandle) {
        var pairingHandle: RpPairingFileHandle?
        let parseError: UnsafeMutablePointer<IdeviceFfiError>? = pairingData.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> UnsafeMutablePointer<IdeviceFfiError>? in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            return rp_pairing_file_from_bytes(base, UInt(raw.count), &pairingHandle)
        }
        if let parseError {
            let code = parseError.pointee.code
            let message = parseError.pointee.message.map { String(cString: $0) } ?? L10n.string("unknown error")
            idevice_error_free(parseError)
            throw L10n.format("Remote Pairing pairing record read failed (%@): %@", String(code), message)
        }
        guard let rpPairing = pairingHandle else {
            throw L10n.string("Remote Pairing pairing record could not be read.")
        }
        defer { rp_pairing_file_free(rpPairing) }
        
        return try await Task.detached(priority: .userInitiated) {
            var address = sockaddr_in()
            memset(&address, 0, MemoryLayout<sockaddr_in>.size)
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = CFSwapInt16HostToBig(49152)
            guard inet_pton(AF_INET, "10.7.0.1", &address.sin_addr) == 1 else {
                throw L10n.string("Invalid LocalDevVPN peer address.")
            }
            
            var newAdapter: AdapterHandle?
            var newHandshake: RsdHandshakeHandle?
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { ptr in
                    tunnel_create_rppairing(
                        ptr,
                        socklen_t(MemoryLayout<sockaddr_in>.size),
                        "StosDebug",
                        rpPairing,
                        nil,
                        nil,
                        &newAdapter,
                        &newHandshake
                    )
                }
            }
            if let result {
                let code = result.pointee.code
                let message = result.pointee.message.map { String(cString: $0) } ?? L10n.string("unknown error")
                idevice_error_free(result)
                throw L10n.format("Tunnel creation failed (%@): %@", String(code), message)
            }
            guard let newAdapter, let newHandshake else {
                throw L10n.string("Tunnel creation returned no adapter.")
            }
            return (newAdapter, newHandshake)
        }.value
    }
    
    /// Publishes the new tunnel handles on the main actor.
    ///
    /// Previous adapter/handshake handles are intentionally not freed here:
    /// JIT scripts, DDI mounting and icon fetches may still be holding local
    /// copies on other threads. The previous implementation also replaced them
    /// without freeing; only the old heartbeat is stopped (unless it is the
    /// same heartbeat this tunnel reuses).
    @MainActor
    private func installTunnel(
        adapter: AdapterHandle,
        handshake: RsdHandshakeHandle,
        heartbeat: LockdownHeartbeat?,
        route: TunnelRoute,
        detail: String
    ) {
        let oldHeartbeat = self.lockdownHeartbeat
        let newConnectionID = UUID()
        
        self.adapter = adapter
        self.handshake = handshake
        self.lockdownHeartbeat = heartbeat
        self.connectionRoute = route
        self.connectionDetail = detail
        self.connectionID = newConnectionID
        self.tunnelDesired = true
        self.reconnectRetryCount = 0
        self.reconnectRetryTask?.cancel()
        self.reconnectRetryTask = nil
        
        if oldHeartbeat !== heartbeat { oldHeartbeat?.stop() }
        if let heartbeat {
            heartbeat.setOnEnded { [weak self, weak heartbeat] reason in
                Task { @MainActor [weak self, weak heartbeat] in
                    guard let self, let heartbeat, self.lockdownHeartbeat === heartbeat else { return }
                    ConnectionLog.log("Heartbeat ended unexpectedly (\(reason)); restarting tunnel.")
                    self.restartTunnel(reason: "heartbeat ended")
                }
            }
        }
        
        TunnelKeepAlive.shared.tunnelDidConnect()
        resetDDIStateForNewConnection()
        ConnectionLog.log("Connected via \(route.displayName)\(detail.isEmpty ? "" : " (\(detail))").")
        runCheckMounted(mountIfNeeded: true)
    }
    
    /// Lightweight RSD liveness probe used by the tunnel supervisor. Runs off
    /// the main actor and times out so a dead socket cannot stall the monitor.
    func checkTunnelHealth(timeout: TimeInterval = 4) async -> TunnelHealthProbeOutcome {
        guard let adapter, let handshake, let connectionID else { return .failed }

        let probe: TunnelHealthProbe
        if let existing = healthProbe, healthProbeConnectionID == connectionID {
            probe = existing
        } else {
            let newProbe = TunnelHealthProbe(connectionID: connectionID)
            healthProbe = newProbe
            healthProbeConnectionID = connectionID
            // Unstructured on purpose: a blocked FFI probe must not keep the
            // timeout path waiting for it, and its late result is observed by
            // a later call through the shared probe handle.
            DispatchQueue.global(qos: .utility).async {
                let healthy = probeTunnelHealth(adapter: adapter, handshake: handshake)
                newProbe.finish(healthy)
            }
            probe = newProbe
        }

        guard let completed = await waitForHealthProbe(probe, timeout: timeout) else {
            // Keep the in-flight probe for the next call; a slow healthy probe
            // must not be reported as a failure.
            return .timedOut
        }
        if healthProbe === probe {
            healthProbe = nil
            healthProbeConnectionID = nil
        }
        return completed ? .healthy : .failed
    }

    private func waitForHealthProbe(_ probe: TunnelHealthProbe, timeout: TimeInterval) async -> Bool? {
        let waiterID = UUID()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool?, Never>) in
            let gate = HealthProbeGate()
            let finish: @Sendable (Bool?) -> Void = { value in
                if gate.claim() {
                    continuation.resume(returning: value)
                }
            }
            probe.addWaiter(waiterID) { value in
                finish(value)
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
                probe.removeWaiter(waiterID)
                finish(nil)
            }
        }
    }
    
    private func connectionFailureMessage(
        failures: [(format: PairingRecordFormat, error: Error)],
        record: PairingRecord
    ) -> String {
        var lines = [L10n.string("Unable to connect to this device:")]
        for failure in failures {
            lines.append(L10n.format("• %@: %@", failure.format.displayName, failure.error.localizedDescription))
        }
        if !record.supportsDirectNoVPN {
            lines.append(L10n.string("This pairing file only contains Remote Pairing credentials. A VPN-free direct connection needs a classic lockdown pairing record (for example idevice_pair's Lockdown export, jitterbugpair, or a combined pairing file)."))
        }
        if failures.contains(where: { failure in
            failure.format == .lockdown
                && (failure.error as? DirectLockdownTunnelError)?.isNoSourceCandidates == true
        }) {
            lines.append(L10n.string("Connect to Wi-Fi or enable Personal Hotspot, then try again."))
        }
        if record.supportsRemotePairing && failures.contains(where: { $0.format == .remotePairing }) {
            lines.append(L10n.string("For the LocalDevVPN fallback, make sure LocalDevVPN is connected."))
        }
        return lines.joined(separator: "\n")
    }
    
    
    func startDebugApp(bundleID: String? = nil, pid: Int? = nil, forcePID: Bool = false, launchApp: Bool = false, useScript: Bool = false, script: Scripts? = nil, whenJSCreated: ((RunJSViewModel) -> Void)? = nil) -> Int {
        
        guard let adapter, let handshake else {
            print("Tunnel not initialized")
            return 1
        }
        
        var err: UnsafeMutablePointer<IdeviceFfiError>?
        
        var remoteServer: RemoteServerHandle?
        err = remote_server_connect_rsd(adapter, handshake, &remoteServer)
        
        if let err {
            print("Remote server failed: \(err.pointee.message.string)")
            return 1
        }
        
        var debugProxy: DebugProxyHandle?
        err = debug_proxy_connect_rsd(adapter, handshake, &debugProxy)
        
        if let err {
            print("Debug proxy failed: \(err.pointee.message.string)")
            return 1
        }
        
        var finalPID = UInt64(pid ?? 0)
        let hudEnabled = MetalHUD.isEnabled
        let hudEnvironment = MetalHUD.environmentVariables
        
        if let bundleID, let pid, launchApp {
            var backPid: UInt64 = 0
            var processControl: ProcessControlHandle?
            err = process_control_new(remoteServer, &processControl)
            
            if err == nil {
                err = bundleID.withCString { cBundleID in
                    withCStringArray(hudEnvironment) { envPtr, envCount in
                        process_control_launch_app(
                            processControl,
                            cBundleID,
                            envPtr,
                            envCount,
                            nil,
                            0,
                            false,
                            hudEnabled,
                            &backPid
                        )
                    }
                }
                
            }
            
            // With Metal HUD on, the app was relaunched (kill_existing), so the
            // old PID is gone; use the PID returned by the launch even if the
            // URL asked to force the original one.
            if backPid != pid && finalPID != 0 && (!forcePID || hudEnabled) {
                finalPID = backPid
            }
            
            if let processControl {
                if err == nil {
                    _ = process_control_disable_memory_limit(processControl, finalPID)
                }
                process_control_free(processControl)
            }
            
        } else if let bundleID {
            var processControl: ProcessControlHandle?
            err = process_control_new(remoteServer, &processControl)
            
            if err == nil {
                err = bundleID.withCString { cBundleID in
                    withCStringArray(hudEnvironment) { envPtr, envCount in
                        process_control_launch_app(
                            processControl,
                            cBundleID,
                            envPtr,
                            envCount,
                            nil,
                            0,
                            true,
                            hudEnabled,
                            &finalPID
                        )
                    }
                }
                
                _ = process_control_disable_memory_limit(processControl, finalPID)
                process_control_free(processControl)
            }
        }
        
        if finalPID == 0 {
            return 2
        }
        
        debug_proxy_send_ack(debugProxy)
        debug_proxy_send_ack(debugProxy)
        
        var disableResponse: UnsafeMutablePointer<CChar>?
        let disableAckCommand = debugserver_command_new("QStartNoAckMode", nil, 0);
        debug_proxy_send_command(debugProxy, disableAckCommand, &disableResponse)
        debugserver_command_free(disableAckCommand)
        debug_proxy_set_ack_mode(debugProxy, 0);
        
        
        if useScript, let script {
            let semaphore: dispatch_semaphore_t = DispatchSemaphore(value: 0)
            
            let viewModel = RunJSViewModel(pid: Int(finalPID), debugProxy: debugProxy, remoteServer: remoteServer, semaphore: semaphore)
            
            whenJSCreated?(viewModel)
            
            jsViewModel = viewModel
            
            guard let scriptData = script.scriptData  else {
                Alert.showSyncAlert(title: L10n.string("Missing Script Data"), message: L10n.string("Unable to get the Script Data"), alertHandler: { _ in })
                debug_proxy_free(debugProxy)
                return 3
            }
            
            if jsViewModel?.runScript(data: scriptData, name: script.scriptName) != nil {
                semaphore.wait()
                let _ = debug_proxy_send_raw(debugProxy, "\\x03", 1)
                
                if !script.persistent {
                    if let (key, _) = Scripts.customScript.first(where: { $0.value == script }) {
                        Scripts.customScript.removeValue(forKey: key)
                    }
                }
                
                usleep(500);
                
                debug_proxy_free(debugProxy)
            }
        } else {
            let attachStr = String(format: "vAttach;%llx", finalPID)
            let attachCmd = debugserver_command_new(attachStr, nil, 0)
            
            var response: UnsafeMutablePointer<CChar>?
            _ = debug_proxy_send_command(debugProxy, attachCmd, &response)
            
            if response != nil {
                idevice_string_free(response)
            }
            
            debugserver_command_free(attachCmd)
            
            if let detachCmd = debugserver_command_new("D", nil, 0) {
                var detachResp: UnsafeMutablePointer<CChar>?
                for _ in 0..<3 {
                    _ = debug_proxy_send_command(debugProxy, detachCmd, &detachResp)
                }
                if detachResp != nil {
                    idevice_string_free(detachResp)
                }
                debugserver_command_free(detachCmd)
            }
        }
        
        
        
        return 0
    }
    
    /// Launches an app without enabling JIT or attaching a debugger.
    ///
    /// Used by the "All Apps" tab: when the Metal HUD setting is on the app is
    /// relaunched with `MTL_HUD_ENABLED=1`; when it is off the app is simply
    /// opened without terminating a running instance. No Developer Disk Image
    /// or get-task-allow entitlement is needed.
    ///
    /// - Returns: `nil` on success, otherwise a localized error message.
    @discardableResult
    func launchApp(bundleID: String) -> String? {
        guard let adapter, let handshake else {
            return L10n.string("StosDebug is not connected to the device yet. Wait for the tunnel to connect, then try again.")
        }
        
        var remoteServer: RemoteServerHandle?
        if let error = remote_server_connect_rsd(adapter, handshake, &remoteServer) {
            return L10n.format("Remote server failed: %@", consumeErrorMessage(error))
        }
        defer {
            if let remoteServer { remote_server_free(remoteServer) }
        }
        
        var processControl: ProcessControlHandle?
        if let error = process_control_new(remoteServer, &processControl) {
            return L10n.format("Process control failed: %@", consumeErrorMessage(error))
        }
        guard let processControl else {
            return L10n.string("Process control failed: no handle")
        }
        defer { process_control_free(processControl) }
        
        var pid: UInt64 = 0
        let hudEnabled = MetalHUD.isEnabled
        let environment = hudEnabled ? ["MTL_HUD_ENABLED=1"] : []
        let launchError = bundleID.withCString { cBundleID in
            withCStringArray(environment) { envPtr, envCount in
                process_control_launch_app(
                    processControl,
                    cBundleID,
                    envPtr,
                    envCount,
                    nil,
                    0,
                    false,
                    hudEnabled,
                    &pid
                )
            }
        }
        if let launchError {
            return L10n.format("Failed to launch app: %@", consumeErrorMessage(launchError))
        }
        
        ConnectionLog.log("Launched \(bundleID) from All Apps with Metal HUD \(hudEnabled ? "on" : "off") (pid \(pid)).")
        return nil
    }
    
    private func consumeErrorMessage(_ error: UnsafeMutablePointer<IdeviceFfiError>) -> String {
        let message = error.pointee.message.string
        idevice_error_free(error)
        return message
    }
    
    /// Fetches the installed user apps once, returning both the full list and
    /// the subset that carries get-task-allow (eligible for JIT). Using one
    /// installation_proxy query for both lists avoids blocking the main actor
    /// twice when the Apps screen loads.
    func listAppCategories() throws -> (all: [SideApp], debuggable: [SideApp]) {
        var client: InstallationProxyClientHandle? = nil

        let error = installation_proxy_connect_rsd(adapter, handshake, &client)
        if let error = error?.pointee {
            print("First one")
            print(error.message.string)
            return ([], [])
        }

        defer { installation_proxy_client_free(client) }

        var resultPlist: UnsafeMutableRawPointer? = nil
        var resultCount: Int = 0
        let getAppsError = installation_proxy_get_apps(client, "User", nil, 0, &resultPlist, &resultCount)
        if let error = getAppsError {
            print("second one")
            print(error.pointee.message.string)
            return ([], [])
        }

        guard let appsPointer = resultPlist else { return ([], []) }
        let appsArray = appsPointer.assumingMemoryBound(to: plist_t?.self)

        defer {
            for i in 0..<resultCount {
                if let node = appsArray[i] {
                    plist_free(node)
                }
            }
        }
        
        var allApps: [SideApp] = []
        var debuggableApps: [SideApp] = []
        
        for i in 0..<resultCount {
            guard let app = appsArray[i] else { continue }
            
            var isDebuggable = false
            if let entitlements = plist_dict_get_item(app, "Entitlements"),
               let getTaskNode = plist_dict_get_item(entitlements, "get-task-allow") {
                var isAllowed: UInt8 = 0
                plist_get_bool_val(getTaskNode, &isAllowed)
                isDebuggable = isAllowed != 0
            }
            
            guard let bidNode = plist_dict_get_item(app, "CFBundleIdentifier") else { continue }
            var bidC: UnsafeMutablePointer<CChar>? = nil
            plist_get_string_val(bidNode, &bidC)
            guard let bidCString = bidC, bidCString[0] != 0 else {
                free(bidC)
                continue
            }
            let bundleID = String(cString: bidCString)
            free(bidC)
            
            // Prefer the display name, like StikDebug's app list, so script
            // assignments such as "Manic EMU" / "DolphiniOS" match the names
            // users see and the names in AutoScriptAssignments.
            var appName = L10n.string("Unknown")
            for key in ["CFBundleDisplayName", "CFBundleName"] {
                guard let nameNode = plist_dict_get_item(app, key) else { continue }
                var nameC: UnsafeMutablePointer<CChar>? = nil
                plist_get_string_val(nameNode, &nameC)
                if let nameCString = nameC, nameCString[0] != 0 {
                    appName = String(cString: nameCString)
                    free(nameC)
                    break
                }
                free(nameC)
            }
            
            let sideApp = SideApp(name: appName, bundleIdentifier: bundleID)
            allApps.append(sideApp)
            if isDebuggable {
                debuggableApps.append(sideApp)
            }
        }
        
        return (allApps, debuggableApps)
    }
    
    func listApps(gettaskallow: Bool = true) throws -> [SideApp] {
        let categories = try listAppCategories()
        return gettaskallow ? categories.debuggable : categories.all
    }
    
    
    func getAppIcon(bundleID: String) async -> Data? {
        let adapter = adapter
        let handshake = handshake
        
        return await Task.detached(priority: .userInitiated) {
            var client: SpringBoardServicesClientHandle?
            
            if springboard_services_connect_rsd(adapter, handshake, &client) != nil {
                return nil
            }
            
            var iconData: UnsafeMutableRawPointer?
            var iconDataLen: Int = 0
            
            if springboard_services_get_icon(client, bundleID, &iconData, &iconDataLen) != nil {
                springboard_services_free(client)
                return nil
            }
            
            springboard_services_free(client)
            
            return Data(bytes: iconData!, count: iconDataLen)
        }.value
    }
    
}

struct SideApp: Codable, Identifiable, Equatable {
    var id: String { bundleIdentifier }
    var name: String
    var bundleIdentifier: String
    var version: String?
    var appIcon: Data?
    var path: String? // .app path, not ipa
    var isSideStore: Bool {
        bundleIdentifier == Bundle.main.bundleIdentifier ?? "io.sidestore.SideStore.next"
    }
    
    init(name: String, bundleIdentifier: String, version: String? = nil, appIcon: Data? = nil, path: String? = nil) {
        self.name = name
        self.bundleIdentifier = bundleIdentifier
        self.version = version
        self.appIcon = appIcon
        self.path = path
    }
    
    
    
}


// extension String: @retroactive Error {}
extension String: LocalizedError {
    public var errorDescription: String? { self }
}

extension OpaquePointer: @retroactive @unchecked Sendable {
    
}


// MARK: - Helpers

extension UnsafeRawBufferPointer {
    var uint8Pointer: UnsafePointer<UInt8> { baseAddress!.assumingMemoryBound(to: UInt8.self) }
}

extension UnsafePointer where Pointee == CChar {
    var string: String {
        String(cString: self)
    }
}
