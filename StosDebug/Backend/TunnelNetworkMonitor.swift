//
//  TunnelNetworkMonitor.swift
//  StosDebug
//
//  Keeps the tunnel alive across app/background and network transitions:
//
//  * NWPathMonitor watches Wi-Fi / hotspot / interface changes. When the path
//    changes and is usable, DeviceManager is asked to rebuild the tunnel with a
//    fresh heartbeat and fresh source-address candidates.
//  * Returning to the foreground runs a lightweight RSD liveness probe and
//    reconnects when the tunnel died in the background.
//  * A periodic health check catches a tunnel that went stale without a path
//    notification; the heartbeat callback also requests a reconnect when the
//    lockdown heartbeat ends unexpectedly.
//

import Foundation
import Network
import SwiftUI

@MainActor
final class TunnelNetworkMonitor {
    static let shared = TunnelNetworkMonitor()

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.stossy11.stosdebug.network-monitor")
    private var started = false
    private var lastSignature: String?
    private var lastSatisfied = false
    private var restartTask: Task<Void, Never>?
    private var healthLoopTask: Task<Void, Never>?
    private var isCheckingHealth = false

    private init() {}

    func start() {
        guard !started else { return }
        started = true

        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            let signature = Self.signature(for: path)
            Task { @MainActor [weak self] in
                self?.handlePathChange(satisfied: satisfied, signature: signature)
            }
        }
        monitor.start(queue: queue)
        startHealthLoop()
        ConnectionLog.log("Network monitor started.")
    }

    private nonisolated static func signature(for path: NWPath) -> String {
        let interfaces = path.availableInterfaces
            .filter { isRelevantInterface($0.name) }
            .map { "\($0.name):\(String(describing: $0.type))" }
            .sorted()
            .joined(separator: ",")
        let candidates = DirectLockdownTransport.candidates()
            .map { "\($0.interfaceName)=\($0.ipv4)" }
            .joined(separator: ",")
        return "\(String(describing: path.status))|\(interfaces)|\(candidates)"
    }

    /// Avoid reacting to unrelated virtual interfaces (awdl, llw, anpi, …)
    /// whose presence can flap without changing the tunnel's route.
    private nonisolated static func isRelevantInterface(_ name: String) -> Bool {
        name.hasPrefix("en")
            || name.hasPrefix("bridge")
            || name.hasPrefix("pdp")
            || name.hasPrefix("utun")
            || name.hasPrefix("ipsec")
    }

    private func handlePathChange(satisfied: Bool, signature: String) {
        let previous = lastSignature
        lastSignature = signature
        lastSatisfied = satisfied

        guard let previous, previous != signature else { return }
        ConnectionLog.log("Network path changed (satisfied=\(satisfied)).")
        guard satisfied else { return }

        let manager = DeviceManager.shared
        guard manager.tunnelDesired || manager.adapter != nil else { return }
        scheduleRestart(reason: "network change", delay: 1.5, requireSatisfied: true)
    }

    func handleScenePhase(_ phase: ScenePhase) {
        guard phase == .active else { return }
        // Do not cancel an in-progress probe: if one is already running, this
        // call returns from `confirmConnectionHealth` and the existing probe
        // finishes the check. That avoids a rapid active/active sequence
        // leaving no check in flight.
        Task { @MainActor [weak self] in
            await self?.handleBecameActive()
        }
    }

    private func handleBecameActive() async {
        let manager = DeviceManager.shared
        guard manager.tunnelDesired, !manager.isTunnelConnecting else { return }

        if manager.adapter == nil {
            scheduleRestart(reason: "foreground reconnect", delay: 0.3, requireSatisfied: false)
            return
        }
        await confirmConnectionHealth(reason: "foreground health check failed")
    }

    private func startHealthLoop() {
        healthLoopTask?.cancel()
        healthLoopTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard !Task.isCancelled, let self else { return }
                await self.runHealthCheckIfNeeded()
            }
        }
    }

    private func runHealthCheckIfNeeded() async {
        let manager = DeviceManager.shared
        guard manager.tunnelDesired,
              manager.adapter != nil,
              !manager.isTunnelConnecting,
              !isCheckingHealth else { return }
        await confirmConnectionHealth(reason: "health check failed")
    }

    /// Runs at most one health probe at a time (foreground and periodic checks
    /// share `isCheckingHealth`). A failed first probe is confirmed with a
    /// second probe before the tunnel is torn down and rebuilt.
    private func confirmConnectionHealth(reason: String) async {
        let manager = DeviceManager.shared
        guard !isCheckingHealth,
              manager.tunnelDesired,
              manager.adapter != nil,
              !manager.isTunnelConnecting,
              let connectionID = manager.connectionID else { return }

        isCheckingHealth = true
        defer { isCheckingHealth = false }

        let firstProbe = await manager.checkTunnelHealth()
        guard !Task.isCancelled,
              manager.connectionID == connectionID,
              manager.tunnelDesired,
              manager.adapter != nil,
              !manager.isTunnelConnecting else { return }

        switch firstProbe {
        case .healthy:
            return
        case .timedOut:
            // Timeout is not evidence of a dead tunnel: the shared probe stays
            // in flight and a later check reads its eventual result.
            ConnectionLog.log("Tunnel health probe timed out; leaving the tunnel alone for now.")
            return
        case .failed:
            break
        }

        ConnectionLog.log("Tunnel health probe failed; confirming before reconnecting.")
        try? await Task.sleep(nanoseconds: 400_000_000)
        guard !Task.isCancelled,
              manager.connectionID == connectionID,
              manager.tunnelDesired,
              manager.adapter != nil,
              !manager.isTunnelConnecting else { return }

        let secondProbe = await manager.checkTunnelHealth()
        guard !Task.isCancelled,
              manager.connectionID == connectionID,
              manager.tunnelDesired,
              manager.adapter != nil,
              !manager.isTunnelConnecting else { return }

        switch secondProbe {
        case .healthy:
            return
        case .timedOut:
            ConnectionLog.log("Tunnel health confirmation timed out; leaving the tunnel alone for now.")
            return
        case .failed:
            ConnectionLog.log("Tunnel health check failed twice; scheduling a reconnect (\(reason)).")
            scheduleRestart(reason: reason, delay: 0.3, requireSatisfied: false)
        }
    }

    private func scheduleRestart(reason: String, delay: TimeInterval, requireSatisfied: Bool) {
        restartTask?.cancel()
        restartTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            let manager = DeviceManager.shared
            guard manager.tunnelDesired || manager.adapter != nil else { return }
            if requireSatisfied && !self.lastSatisfied {
                ConnectionLog.log("Network is not satisfied yet; waiting for the next path update.")
                return
            }
            manager.restartTunnel(reason: reason)
        }
    }
}
