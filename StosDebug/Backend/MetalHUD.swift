//
//  MetalHUD.swift
//  StosDebug
//
//  Metal HUD injection follows iOS-MetalHUD-Injector: Metal reads
//  `MTL_HUD_ENABLED` from the process environment when it initialises, and
//  process control's `launch_app` takes an environment dictionary. Passing
//  `MTL_HUD_ENABLED=1` to `process_control_launch_app` therefore adds Apple's
//  Metal Performance HUD to any app launched from StosDebug — including App
//  Store apps that do not have get-task-allow.
//
//  The setting is a simple on/off switch (Settings → Performance → Metal HUD).
//

import Foundation
import Darwin

nonisolated enum MetalHUD {
    static let enabledKey = "metalHUDEnabled"

    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: enabledKey)
    }

    /// Environment entries in the `KEY=VALUE` form expected by
    /// `process_control_launch_app`.
    static var environmentVariables: [String] {
        isEnabled ? ["MTL_HUD_ENABLED=1"] : []
    }
}

/// Builds a NULL-terminated C string array for FFI calls that take
/// `(const char *const *items, uintptr_t count)`.
///
/// The returned count excludes the trailing NULL sentinel, which is what the
/// count-based idevice-ffi functions expect.
nonisolated func withCStringArray<R>(
    _ strings: [String],
    _ body: (UnsafePointer<UnsafePointer<CChar>?>?, UInt) -> R
) -> R {
    if strings.isEmpty {
        return body(nil, 0)
    }

    var cStrings: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
    cStrings.append(nil)
    defer { cStrings.forEach { free($0) } }

    return cStrings.withUnsafeBufferPointer { buffer in
        buffer.baseAddress!.withMemoryRebound(to: UnsafePointer<CChar>?.self, capacity: buffer.count) { rebound in
            body(rebound, UInt(strings.count))
        }
    }
}
