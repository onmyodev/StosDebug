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

enum DeveloperDiskImage: String {
    case image = "https://github.com/doronz88/DeveloperDiskImage/raw/refs/heads/main/PersonalizedImages/Xcode_iOS_DDI_Personalized/Image.dmg"
    case imagetrustcache = "https://github.com/doronz88/DeveloperDiskImage/blob/main/PersonalizedImages/Xcode_iOS_DDI_Personalized/Image.dmg.trustcache"
    case buildManifest = "https://github.com/doronz88/DeveloperDiskImage/raw/refs/heads/main/PersonalizedImages/Xcode_iOS_DDI_Personalized/BuildManifest.plist"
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
    
    @Published var checkMounted: Task<Void, Never>? = nil
    @Published var isMounted: DeviceError = .none
    
    @Published var mountTask: Task<Void, Never>? = nil
    @Published var isMounting: DeviceError = .none
    
    func runMountDDI(_ check: Bool = false) {
        if check && isMounting == .success {
            return
        }
        
        mountTask?.cancel()
        mountTask = Task {
            await MainActor.run {
                isMounting = .loading
            }
            do {
                try await mountPersonalDDI(
                    imagePath: DeveloperDiskImage.image.rawValue,
                    trustcachePath: DeveloperDiskImage.imagetrustcache.rawValue,
                    manifestPath: DeveloperDiskImage.buildManifest.rawValue
                )
                await MainActor.run {
                    isMounting = .success
                }
                
                runCheckMounted()
            } catch {
                await MainActor.run {
                    isMounting = .failure(issue: error.localizedDescription)
                }
            }
        }
    }
    
    /// Human-readable description of the current transport for Settings.
    var connectionStatusText: String {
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
    
    /// Connects to the device.
    ///
    /// A pairing file that contains a classic lockdown record is tried through
    /// the VPN-free direct transport first (unless "Prefer LocalDevVPN" is on).
    /// Remote Pairing records use the original LocalDevVPN tunnel
    /// (`tunnel_create_rppairing` to 10.7.0.1:49152).
    @MainActor
    func setupTunnel() async throws {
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
        let heartbeatToReuse: LockdownHeartbeat? = previousHeartbeat?.isAnswering == true
            ? previousHeartbeat
            : nil
        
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
        if previousRoute == .directNoVPN,
           previousHeartbeat?.isAnswering != true,
           connectionRoute == .directNoVPN,
           lockdownHeartbeat === previousHeartbeat {
            previousHeartbeat?.stop()
            adapter = nil
            handshake = nil
            lockdownHeartbeat = nil
            connectionRoute = nil
            connectionDetail = ""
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
        
        self.adapter = adapter
        self.handshake = handshake
        self.lockdownHeartbeat = heartbeat
        self.connectionRoute = route
        self.connectionDetail = detail
        
        if oldHeartbeat !== heartbeat { oldHeartbeat?.stop() }
        ConnectionLog.log("Connected via \(route.displayName)\(detail.isEmpty ? "" : " (\(detail))").")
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
    
    func isMounted() async throws -> Bool {
        var mounterClient: MounterClientHandle?
        var err = image_mounter_connect_rsd(adapter, handshake, &mounterClient)
        
        if let err {
            throw err.pointee.message.string
        }
        
        var devices: UnsafeMutablePointer<plist_t?>? = nil
        var deviceLength: size_t = 0
        
        err = image_mounter_copy_devices(mounterClient, &devices, &deviceLength)
        if let err {
            throw err.pointee.message.string
        }
        
        if let devicesPointer = devices {
            for i in 0..<Int(deviceLength) {
                if let device = devicesPointer[i] {
                    plist_free(device)
                }
            }
        }
        
        idevice_data_free(devices, UInt(deviceLength * MemoryLayout<UnsafeMutablePointer<plist_t>>.size))
        image_mounter_free(mounterClient)
        
        return deviceLength > 0
    }
    
    func downloadDataAsync(from urlString: String) async throws -> Data {
        guard let url = URL(string: urlString) else {
            throw NSError(domain: "InvalidURL", code: 0)
        }
        
        var request = URLRequest(url: url)
        request.cachePolicy = .useProtocolCachePolicy
        
        let (data, response) = try await URLSession.shared.data(for: request)
        
        if let http = response as? HTTPURLResponse {
            print("Status:", http.statusCode)
        }
        
        return data
    }
    
    func runCheckMounted(mountIfNeeded: Bool = false) {
        checkMounted?.cancel()
        checkMounted = Task {
            do {
                await MainActor.run {
                    isMounted = .loading
                }
                let mounted = try await DeviceManager.shared.isMounted()
                await MainActor.run {
                    isMounted = mounted ? .success : .notMounted
                }
                
                if mountIfNeeded && !mounted {
                    runMountDDI()
                }
            } catch {
                await MainActor.run {
                    isMounted = .failure(issue: error.localizedDescription)
                }
            }
        }
    }
    
    func mountPersonalDDI(
        imagePath: String,
        trustcachePath: String,
        manifestPath: String
    ) async throws {
        let image = try await downloadDataAsync(from: imagePath)
        let trustcache = try await downloadDataAsync(from: trustcachePath)
        let buildManifest = try await downloadDataAsync(from: manifestPath)
        
        var lockdownClient: LockdowndClientHandle?
        var err = lockdownd_connect_rsd(adapter, handshake, &lockdownClient)
        if let err {
            throw err.pointee.message.string
        }
        
        var uniqueChipIdPlist: plist_t?
        err = lockdownd_get_value(lockdownClient, "UniqueChipID", nil, &uniqueChipIdPlist)
        if let err {
            throw err.pointee.message.string
        }
        
        
        var uniqueChipId: UInt64 = 0
        plist_get_uint_val(uniqueChipIdPlist, &uniqueChipId)
        
        
        var mounterClient: MounterClientHandle?
        err = image_mounter_connect_rsd(adapter, handshake, &mounterClient)
        if let err {
            throw err.pointee.message.string
        }
        
        defer {
            image_mounter_free(mounterClient)
            lockdownd_client_free(lockdownClient)
        }
        
        let adapter = adapter
        let handshake = handshake
        try await Task.detached {
            return await withUnsafeBytes(of: image, trustcache, buildManifest) { unsafePointer in
                image_mounter_mount_personalized_rsd(
                    mounterClient,
                    adapter,
                    handshake,
                    unsafePointer[0].uint8Pointer,
                    image.count,
                    unsafePointer[1].uint8Pointer,
                    trustcache.count,
                    unsafePointer[2].uint8Pointer,
                    buildManifest.count,
                    nil, uniqueChipId)
                
            }
        }.value
        
        if let err {
            throw err.pointee.message.string
        }
    }
    
    

}

func withUnsafeBytes<R>(
    of buffers: Data...,
    body: ([UnsafeRawBufferPointer]) throws -> R
) rethrows -> R {
    func open(_ remaining: ArraySlice<Data>, _ ptrs: [UnsafeRawBufferPointer]) throws -> R {
        guard let head = remaining.first else { return try body(ptrs) }
        return try head.withUnsafeBytes { try open(remaining.dropFirst(), ptrs + [$0]) }
    }
    return try open(buffers[...], [])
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
