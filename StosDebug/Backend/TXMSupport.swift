//
//  TXMSupport.swift
//  StosDebug
//
//  TXM capability detection, following StikDebug's implementation
//  (Support/ProcessInfo+TXM.swift). The old StosDebug check looked for
//  /usr/standalone/firmware/FUD/Ap,TrustedExecutionMonitor.img4 under preboot;
//  that path is not reliably available to sandboxed apps on newer iOS builds,
//  so devices were misclassified. StikDebug decides from the hardware
//  identifier and the OS major version instead:
//
//    * iOS 27+: every device has TXM except iPad8,11 / iPad8,12.
//    * iOS 26.x: TXM hardware only (iPhone14,2+ / iPad14,5+).
//    * iOS < 26: no TXM gating.
//
//  `Always Runs Scripts` is a separate, explicit override: it makes script
//  execution happen even when detection says Non-TXM. Unlike StikDebug's
//  override (which only changes the TXM flag), StosDebug always has a fallback
//  script (universal.js) so every app can be forced through the script path.
//

import Foundation

enum TXMDetection {
    /// Keys used by the Settings toggle. `legacyKey` is migrated once in
    /// StosDebugApp.init; it is no longer read for gating.
    static let alwaysRunScriptsKey = "alwaysRunScripts"
    static let legacyForceTXMKey = "forceTXM"

    /// Pure detection so it can be tested without a device.
    ///
    /// - Parameters:
    ///   - hardwareIdentifier: `uname()` machine value, for example `iPhone17,1`.
    ///   - iOSMajorVersion: major OS version (26, 27, …).
    static func isTXMSupported(hardwareIdentifier: String, iOSMajorVersion: Int) -> Bool {
        if iOSMajorVersion >= 27 {
            return hardwareIdentifier != "iPad8,11" && hardwareIdentifier != "iPad8,12"
        }
        if iOSMajorVersion >= 26 {
            return hasTXMSupport(hardwareIdentifier: hardwareIdentifier)
        }
        return false
    }

    /// TXM hardware check used on iOS 26: iPhone14,2 and later, or iPad14,5
    /// and later. Mirrors StikDebug's `hasTXMSupport`.
    static func hasTXMSupport(hardwareIdentifier: String) -> Bool {
        guard let version = deviceVersion(from: hardwareIdentifier) else { return false }
        if hardwareIdentifier.hasPrefix("iPad") {
            return version >= 14.5
        }
        return version >= 14.2
    }

    /// Converts `iPhone17,1` to `17.1`, `iPad14,5` to `14.5`, etc. The minor
    /// component's digit count is used as the decimal scale so `iPhone10,1`
    /// is `10.1`, not `10.01`.
    static func deviceVersion(from identifier: String) -> Double? {
        let patterns = [#"iPhone(\d+),(\d+)"#, #"iPad(\d+),(\d+)"#]

        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(
                    in: identifier,
                    range: NSRange(identifier.startIndex..., in: identifier)
                  ),
                  let majorRange = Range(match.range(at: 1), in: identifier),
                  let minorRange = Range(match.range(at: 2), in: identifier),
                  let major = Double(identifier[majorRange]),
                  let minor = Double(identifier[minorRange]) else {
                continue
            }

            let divisor = pow(10.0, Double(String(Int(minor)).count))
            return major + (minor / divisor)
        }
        return nil
    }
}

public extension ProcessInfo {
    /// `uname()` hardware identifier, such as `iPhone17,1`.
    var hardwareIdentifier: String {
        var systemInfo = utsname()
        uname(&systemInfo)
        return withUnsafePointer(to: &systemInfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) {
                String(cString: $0)
            }
        }
    }

    /// The real hardware/OS detection, without the user override.
    var alhasTXM: Bool {
        TXMDetection.isTXMSupported(
            hardwareIdentifier: hardwareIdentifier,
            iOSMajorVersion: operatingSystemVersion.majorVersion
        )
    }

    /// Whether "Always Runs Scripts" is enabled in Settings.
    var isTXMOverridden: Bool {
        UserDefaults.standard.bool(forKey: TXMDetection.alwaysRunScriptsKey)
    }

    /// Effective TXM decision used by all script gates.
    ///
    /// When "Always Runs Scripts" is on this is true even on a Non-TXM device,
    /// so tapping an app (or an `enableJIT` URL) takes the script path instead
    /// of the attach/detach-only path.
    var hasTXM: Bool {
        isTXMOverridden || alhasTXM
    }

    /// Value shown in Settings so a bad detection or an active override is
    /// visible instead of silent.
    var txmStatusText: String {
        if isTXMOverridden {
            return alhasTXM
                ? L10n.string("TXM (Always Runs Scripts)")
                : L10n.string("Non-TXM (Always Runs Scripts)")
        }
        return alhasTXM ? L10n.string("TXM") : L10n.string("Non-TXM")
    }
}
