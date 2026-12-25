//
//  Scripts.swift
//  StosDebug
//
//  Created by Stossy11 on 28/3/2026.
//
//  Built-in JIT scripts now come from StikDebug's Scripts folder
//  (universal.js, Geode.js, legacy.js, maciOS.js) and the app-to-script
//  assignments mirror StikDebug's AutoScriptAssignments. The old
//  universal+manic.jitrpl patch format is gone: the scripts are bundled as-is.
//

import Foundation

nonisolated struct Scripts: Equatable {
    let name: String
    let customURL: URL?
    let customData: Data?
    let persistent: Bool

    static var customScript: [String: Scripts] = [:]

    static let universal = Scripts("universal.js")
    static let geode = Scripts("Geode.js")
    static let legacy = Scripts("legacy.js")
    static let maciOS = Scripts("maciOS.js")

    /// App names exactly as StikDebug's AutoScriptAssignments lists them, with
    /// the latest script each one should use. `listApps()` prefers
    /// CFBundleDisplayName so these names match what the picker shows.
    private static let builtinAssignments: [(names: Set<String>, script: Scripts)] = [
        (["Amethyst", "Andarium", "MeloNX", "XeniOS", "MeloCafe", "MeloCafé", "Manic EMU",
          "DukeX", "TachyonU", "touchHLE", "HyperHLE", "Applesauce", "RPCS3",
          "AetherPS4", "Husk", "Utsuro", "Henge", "Swipterm"], .universal),
        (["Geode"], .geode),
        (["UTM", "DolphiniOS", "Flycast", "ARMSX2 iOS"], .legacy),
        (["maciOS"], .maciOS)
    ]

    static func custom(name: String, url: URL) -> Scripts {
        Scripts(name, customURL: url)
    }

    static func custom(name: String, data: Data, persistent: Bool = false) -> Scripts {
        Scripts(name, customData: data, persistent: persistent)
    }

    private init(_ name: String, customData: Data?, persistent: Bool) {
        self.name = name
        self.customData = customData
        self.customURL = nil
        self.persistent = persistent
    }

    private init(_ name: String, customURL: URL? = nil) {
        self.name = name
        self.customURL = customURL
        self.customData = nil
        self.persistent = true
    }

    /// Picks the script StikDebug would pick for this app name.
    ///
    /// Matching is exact (case-insensitive) first, then substring, and finally
    /// falls back to universal.js. Unlike StikDebug's override, this always
    /// yields a runnable script, which is what makes "Always Runs Scripts" work
    /// for apps that are not in the built-in list.
    static func getScriptFromName(_ name: String) -> Scripts {
        if let script = customScript[name] { return script }

        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .universal }

        if let exact = builtinAssignments.first(where: { assignment in
            assignment.names.contains { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
        }) {
            return exact.script
        }

        let lowered = trimmed.lowercased()
        if let partial = builtinAssignments.first(where: { assignment in
            assignment.names.contains { lowered.contains($0.lowercased()) }
        }) {
            return partial.script
        }

        return .universal
    }
}

extension Scripts {
    var scriptPath: URL {
        if let customURL { return customURL }
        if let libraryItem = ScriptLibrary.scriptItem(named: name) { return libraryItem.url }
        return Bundle.main.bundleURL.appendingPathComponent(name)
    }

    var scriptName: String { name }

    var scriptData: Data? {
        if let data = customData {
            return data
        }

        if let url = customURL {
            return try? Data(contentsOf: url)
        }

        // Prefer the copy in Documents/scripts (which is what the Scripts tab
        // shows and what the built-in read-only editor views), then the bundle.
        if let libraryItem = ScriptLibrary.scriptItem(named: name),
           let data = try? Data(contentsOf: libraryItem.url) {
            return data
        }

        let bundleURL = Bundle.main.bundleURL.appendingPathComponent(name)
        if let data = try? Data(contentsOf: bundleURL) {
            return data
        }

        if let url = Bundle.main.url(forResource: name, withExtension: nil) {
            return try? Data(contentsOf: url)
        }

        return nil
    }
}
