//
//  StosDebugApp.swift
//  StosDebug
//
//  Created by Stossy11 on 27/3/2026.
//

import SwiftUI

@main
struct StosDebugApp: App {
    
    init() {
        // Older builds used "forceTXM" for the same idea; carry an enabled
        // choice over to the new "Always Runs Scripts" setting once.
        let defaults = UserDefaults.standard
        if defaults.object(forKey: TXMDetection.alwaysRunScriptsKey) == nil,
           defaults.bool(forKey: TXMDetection.legacyForceTXMKey) {
            defaults.set(true, forKey: TXMDetection.alwaysRunScriptsKey)
        }

        let cache = URLCache(
            memoryCapacity: 50 * 1024 * 1024,
            diskCapacity: 512 * 1024 * 1024
        )
        URLCache.shared = cache
    }
    
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
