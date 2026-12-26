//
//  BackgroundKeepAlive.swift
//  StosDebug
//
//  Ported from StikDebug's BackgroundAudioManager / BackgroundLocationManager:
//  the tunnel is kept alive while StosDebug is in the background using either
//  a looping silent audio session or low-accuracy background location updates.
//  Both managers are singletons so SwiftUI view re-renders cannot tear down the
//  keep-alive session (the old view-owned LocationDelegate could do that).
//
//  Keep-alive only runs while the tunnel is connected and the app is in the
//  background. TunnelKeepAlive coordinates the managers and a short
//  beginBackgroundTask grace period.
//

import AVFoundation
import CoreLocation
import UIKit

enum KeepAliveMethod: String, CaseIterable, Identifiable {
    case silentAudio
    case backgroundLocation

    var id: String { rawValue }

    static let storageKey = "backgroundKeepAliveMethod"

    static var current: Self {
        UserDefaults.standard.string(forKey: storageKey)
            .flatMap(Self.init(rawValue:)) ?? .silentAudio
    }

    static func select(_ method: Self) {
        let previous = current
        guard method != previous else { return }
        UserDefaults.standard.set(method.rawValue, forKey: storageKey)

        switch previous {
        case .silentAudio:
            BackgroundAudioManager.shared.configurationDidChange()
        case .backgroundLocation:
            BackgroundLocationManager.shared.configurationDidChange()
        }

        switch method {
        case .silentAudio:
            BackgroundAudioManager.shared.configurationDidChange()
        case .backgroundLocation:
            BackgroundLocationManager.shared.requestAuthorizationIfNeeded()
            BackgroundLocationManager.shared.configurationDidChange()
        }
    }
}

final class BackgroundAudioManager {
    static let shared = BackgroundAudioManager()

    private var engine = AVAudioEngine()
    private var player = AVAudioPlayerNode()
    private var isRunning = false
    private var activityCount = 0
    private var healthCheckTimer: Timer?
    private var isInBackground = UIApplication.shared.applicationState == .background

    private init() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(didEnterBackground(_:)),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(willEnterForeground(_:)),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleInterruption),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleMediaServicesReset),
            name: AVAudioSession.mediaServicesWereResetNotification,
            object: nil
        )
    }

    func configurationDidChange() {
        refreshRunningState()
    }

    func requestStart() {
        activityCount += 1
        refreshRunningState()
    }

    func requestStop() {
        activityCount = max(activityCount - 1, 0)
        refreshRunningState()
    }

    private func refreshRunningState() {
        let shouldRun = isInBackground && activityCount > 0 && KeepAliveMethod.current == .silentAudio
        guard shouldRun != isRunning else {
            if shouldRun {
                recoverIfNeeded()
            }
            return
        }

        isRunning = shouldRun
        if shouldRun {
            ConnectionLog.log("Keep-alive: starting silent audio.")
            startEngine()
            startHealthCheck()
        } else {
            healthCheckTimer?.invalidate()
            healthCheckTimer = nil
            player.stop()
            engine.stop()
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    @objc private func didEnterBackground(_ notification: Notification) {
        isInBackground = true
        refreshRunningState()
    }

    @objc private func willEnterForeground(_ notification: Notification) {
        isInBackground = false
        refreshRunningState()
    }

    private func startEngine() {
        do {
            engine.stop()
            player.stop()
            engine = AVAudioEngine()
            player = AVAudioPlayerNode()

            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, options: .mixWithOthers)
            try session.setActive(true)

            engine.attach(player)
            let format = engine.mainMixerNode.outputFormat(forBus: 0)
            engine.connect(player, to: engine.mainMixerNode, format: format)

            scheduleSilence()
            try engine.start()
            player.play()
        } catch {
            ConnectionLog.log("Keep-alive: background audio failed: \(error.localizedDescription)")
        }
    }

    private func scheduleSilence() {
        let format = engine.mainMixerNode.outputFormat(forBus: 0)
        let frameCount = AVAudioFrameCount(format.sampleRate)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else { return }
        buffer.frameLength = frameCount
        // The PCM buffer is zero-initialized: pure silence.
        player.scheduleBuffer(buffer, at: nil, options: .loops)
    }

    // Runs every 2 seconds to reclaim the session if continuous game audio
    // holds it and the interruption-ended notification never fires.
    private func startHealthCheck() {
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            self?.recoverIfNeeded()
        }
        RunLoop.main.add(timer, forMode: .common)
        healthCheckTimer = timer
    }

    private func recoverIfNeeded() {
        guard isRunning, !engine.isRunning || !player.isPlaying else { return }
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            if !engine.isRunning {
                try engine.start()
            }
            player.play()
        } catch {
            // Session still held by a game; retry on the next health-check tick.
        }
    }

    @objc private func handleInterruption(_ notification: Notification) {
        guard let typeValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue),
              type == .ended,
              isRunning else { return }

        try? AVAudioSession.sharedInstance().setActive(true)
        if !engine.isRunning { try? engine.start() }
        player.play()
    }

    @objc private func handleMediaServicesReset() {
        guard isRunning else { return }
        engine = AVAudioEngine()
        player = AVAudioPlayerNode()
        startEngine()
    }
}

final class BackgroundLocationManager: NSObject, CLLocationManagerDelegate {
    static let shared = BackgroundLocationManager()

    private let locationManager = CLLocationManager()
    private var isRunning = false
    private var activityCount = 0
    private var isRequestingAuthorization = false
    private var isInBackground = UIApplication.shared.applicationState == .background

    private override init() {
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        locationManager.distanceFilter = CLLocationDistanceMax
        locationManager.allowsBackgroundLocationUpdates = true
        locationManager.pausesLocationUpdatesAutomatically = false

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(didEnterBackground(_:)),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(willEnterForeground(_:)),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
    }

    func configurationDidChange() {
        refreshRunningState()
    }

    func requestStart() {
        activityCount += 1
        refreshRunningState()
    }

    func requestStop() {
        activityCount = max(activityCount - 1, 0)
        refreshRunningState()
    }

    func requestAuthorizationIfNeeded() {
        switch locationManager.authorizationStatus {
        case .authorizedAlways:
            return
        case .authorizedWhenInUse, .notDetermined:
            guard !isRequestingAuthorization else { return }
            isRequestingAuthorization = true
            locationManager.requestAlwaysAuthorization()
        case .denied, .restricted:
            restoreAudioFallback()
        @unknown default:
            restoreAudioFallback()
        }
    }

    private func refreshRunningState() {
        let shouldRun = isInBackground && activityCount > 0 && KeepAliveMethod.current == .backgroundLocation
        guard shouldRun != isRunning else { return }

        isRunning = shouldRun
        guard shouldRun else {
            locationManager.stopUpdatingLocation()
            return
        }

        switch locationManager.authorizationStatus {
        case .authorizedAlways:
            ConnectionLog.log("Keep-alive: starting background location updates.")
            locationManager.startUpdatingLocation()
        case .authorizedWhenInUse:
            locationManager.requestAlwaysAuthorization()
        case .notDetermined:
            requestAuthorizationIfNeeded()
        case .denied, .restricted:
            restoreAudioFallback()
        @unknown default:
            restoreAudioFallback()
        }
    }

    @objc private func didEnterBackground(_ notification: Notification) {
        isInBackground = true
        refreshRunningState()
    }

    @objc private func willEnterForeground(_ notification: Notification) {
        isInBackground = false
        refreshRunningState()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            isRequestingAuthorization = false
            if isRunning {
                manager.startUpdatingLocation()
            }
        case .denied, .restricted:
            if isRunning || isRequestingAuthorization {
                isRequestingAuthorization = false
                restoreAudioFallback()
            }
        case .notDetermined:
            return
        @unknown default:
            if isRunning || isRequestingAuthorization {
                isRequestingAuthorization = false
                restoreAudioFallback()
            }
        }
    }

    private func restoreAudioFallback() {
        guard KeepAliveMethod.current == .backgroundLocation else { return }
        ConnectionLog.log("Keep-alive: background location is unavailable; falling back to silent audio.")
        KeepAliveMethod.select(.silentAudio)
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        // The manager only needs to be running; the fixes themselves are unused.
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // Location fixes may fail indoors — that is fine; the manager just needs
        // to stay running for the background runtime.
    }
}

/// Arms both keep-alive managers while a tunnel is connected and gives iOS a
/// short background-task grace period as the app transitions to the background.
final class TunnelKeepAlive {
    static let shared = TunnelKeepAlive()

    private var tunnelActive = false
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    private init() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(didEnterBackground(_:)),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(willEnterForeground(_:)),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(willTerminate(_:)),
            name: UIApplication.willTerminateNotification,
            object: nil
        )
    }

    func tunnelDidConnect() {
        guard !tunnelActive else { return }
        tunnelActive = true
        ConnectionLog.log("Keep-alive: tunnel active; arming background keep-alive.")
        if UIApplication.shared.applicationState == .background {
            beginBackgroundTaskIfNeeded()
        }
        BackgroundAudioManager.shared.requestStart()
        BackgroundLocationManager.shared.requestStart()
        if KeepAliveMethod.current == .backgroundLocation {
            BackgroundLocationManager.shared.requestAuthorizationIfNeeded()
        }
    }

    func tunnelDidDisconnect() {
        guard tunnelActive else { return }
        tunnelActive = false
        ConnectionLog.log("Keep-alive: tunnel inactive; stopping background keep-alive.")
        BackgroundAudioManager.shared.requestStop()
        BackgroundLocationManager.shared.requestStop()
        endBackgroundTask()
    }

    @objc private func didEnterBackground(_ notification: Notification) {
        guard tunnelActive else { return }
        beginBackgroundTaskIfNeeded()
    }

    @objc private func willEnterForeground(_ notification: Notification) {
        endBackgroundTask()
    }

    @objc private func willTerminate(_ notification: Notification) {
        tunnelDidDisconnect()
    }

    private func beginBackgroundTaskIfNeeded() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "StosDebugTunnelKeepAlive") { [weak self] in
            ConnectionLog.log("Keep-alive: background task expired.")
            self?.endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}
