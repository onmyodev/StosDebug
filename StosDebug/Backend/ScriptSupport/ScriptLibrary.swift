//
//  ScriptLibrary.swift
//  StosDebug
//
//  Manages the scripts directory (Documents/scripts), importing/duplicating
//  custom scripts, and the per-app script assignments.
//
//  Built-in scripts are copied from the app bundle on first use so users can
//  see and duplicate them. Automatic selection (Scripts.getScriptFromName) is
//  still the default for every app; an explicit assignment only overrides the
//  script for that bundle identifier.
//

import Foundation

nonisolated enum ScriptSource: Equatable {
    /// Built-in StikDebug mapping for the app name (universal.js fallback).
    case automatic
    /// Explicit script chosen by the user for this bundle identifier.
    case assigned
}

nonisolated struct ScriptItem: Identifiable, Hashable {
    /// File name inside Documents/scripts, for example `universal.js`.
    let fileName: String
    let url: URL
    let isBuiltIn: Bool

    var id: String { fileName }
}

nonisolated struct ResolvedScript {
    let script: Scripts
    let fileName: String
    let source: ScriptSource
}

nonisolated enum ScriptLibraryError: LocalizedError {
    case invalidFileName(String)
    case notFound(String)
    case readOnlyBuiltIn(String)
    case alreadyExists(String)
    case copyFailed(String)
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidFileName(let name):
            return L10n.format("\"%@\" is not a valid .js file name.", name)
        case .notFound(let name):
            return L10n.format("Script %@ was not found.", name)
        case .readOnlyBuiltIn(let name):
            return L10n.format("%@ is a built-in script and cannot be modified. Duplicate it first.", name)
        case .alreadyExists(let name):
            return L10n.format("A script named %@ already exists.", name)
        case .copyFailed(let reason):
            return L10n.format("Could not import the script: %@", reason)
        case .writeFailed(let reason):
            return L10n.format("Could not save the script: %@", reason)
        }
    }
}

extension Notification.Name {
    /// Posted when scripts are added, removed or edited.
    nonisolated static let scriptLibraryChanged = Notification.Name("StosDebug.scriptLibraryChanged")
    /// Posted when per-app assignments change.
    nonisolated static let scriptAssignmentsChanged = Notification.Name("StosDebug.scriptAssignmentsChanged")
}

nonisolated enum ScriptLibrary {
    static let directoryName = "scripts"
    static let assignmentKey = "BundleScriptMap"
    /// Records the display name that was shown when an assignment was made.
    /// This lets URL-based JIT (LiveContainer sends its own bundle ID plus the
    /// guest app's name) still find the guest app's assignment, and keeps a
    /// container's own assignment from hijacking a guest request.
    static let assignmentNameKey = "BundleScriptAppNames"
    private static let assignmentLock = NSRecursiveLock()

    /// The bundled scripts, in the order they appear in the Scripts tab.
    static let builtInFileNames: [String] = [
        "universal.js",
        "Geode.js",
        "legacy.js",
        "maciOS.js"
    ]

    /// Overridable for tests; in the app this is Documents/scripts.
    static var directoryURL: URL = URL.documentsDirectory.appendingPathComponent(directoryName, isDirectory: true)

    static func isBuiltIn(fileName: String) -> Bool {
        builtInFileNames.contains(fileName)
    }

    /// Rejects folder traversal and requires a `.js` extension, mirroring
    /// StikDebug's ScriptStore.normalizedScriptFileName.
    static func normalizedFileName(_ candidate: String) -> String? {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0") else {
            return nil
        }

        let fileName = URL(fileURLWithPath: trimmed).lastPathComponent
        guard fileName == trimmed,
              fileName != ".",
              fileName != "..",
              URL(fileURLWithPath: fileName).pathExtension.lowercased() == "js" else {
            return nil
        }

        return fileName
    }

    // MARK: - Directory / listing

    /// Creates Documents/scripts if needed and seeds it with the bundled
    /// built-in scripts. Existing files are never overwritten.
    @discardableResult
    static func prepareDirectory(fileManager: FileManager = .default) throws -> URL {
        let directory = directoryURL
        var isDirectory: ObjCBool = false
        let exists = fileManager.fileExists(atPath: directory.path, isDirectory: &isDirectory)

        if exists && !isDirectory.boolValue {
            try fileManager.removeItem(at: directory)
        }
        if !exists || !isDirectory.boolValue {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        for fileName in builtInFileNames {
            let destination = directory.appendingPathComponent(fileName)
            guard let source = bundledScriptURL(named: fileName) else { continue }

            // Keep the Documents copies in sync with the app bundle so a
            // StosDebug update refreshes the built-in scripts. Built-ins are
            // read-only in the UI; users duplicate them to customise.
            let existing = try? Data(contentsOf: destination)
            let bundled = try? Data(contentsOf: source)
            if let existing, let bundled, existing == bundled { continue }

            if let bundled {
                try? bundled.write(to: destination, options: .atomic)
            }
        }
        return directory
    }

    static func bundledScriptURL(named fileName: String) -> URL? {
        let direct = Bundle.main.bundleURL.appendingPathComponent(fileName)
        if FileManager.default.fileExists(atPath: direct.path) { return direct }
        return Bundle.main.url(forResource: fileName, withExtension: nil)
    }

    static func scriptItem(named fileName: String) -> ScriptItem? {
        guard let normalized = normalizedFileName(fileName) else { return nil }
        _ = try? prepareDirectory()
        let url = directoryURL.appendingPathComponent(normalized)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              (try? Data(contentsOf: url)) != nil else { return nil }
        return ScriptItem(fileName: normalized, url: url, isBuiltIn: isBuiltIn(fileName: normalized))
    }

    static func scriptURL(named fileName: String) throws -> URL {
        guard let normalized = normalizedFileName(fileName) else {
            throw ScriptLibraryError.invalidFileName(fileName)
        }
        try prepareDirectory()
        return directoryURL.appendingPathComponent(normalized)
    }

    /// Built-in scripts first (in bundled order), then custom scripts sorted
    /// by file name.
    static func listScripts(fileManager: FileManager = .default) -> [ScriptItem] {
        let directory = (try? prepareDirectory(fileManager: fileManager)) ?? directoryURL
        let urls = (try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let jsURLs = urls.filter { url in
            guard url.pathExtension.lowercased() == "js" else { return false }
            var isDirectory: ObjCBool = false
            return fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) && !isDirectory.boolValue
        }

        let builtIns = builtInFileNames.compactMap { name in
            jsURLs.first { $0.lastPathComponent == name }
        }
        let custom = jsURLs
            .filter { !builtInFileNames.contains($0.lastPathComponent) }
            .sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }

        return (builtIns + custom).map {
            ScriptItem(fileName: $0.lastPathComponent, url: $0, isBuiltIn: isBuiltIn(fileName: $0.lastPathComponent))
        }
    }

    static func builtInScripts(fileManager: FileManager = .default) -> [ScriptItem] {
        listScripts(fileManager: fileManager).filter(\.isBuiltIn)
    }

    static func customScripts(fileManager: FileManager = .default) -> [ScriptItem] {
        listScripts(fileManager: fileManager).filter { !$0.isBuiltIn }
    }

    // MARK: - Import / create / edit / delete

    /// Copies a user-selected `.js` file into Documents/scripts. If the name is
    /// already taken, appends ` (2)`, ` (3)`, … like StikDebug does.
    @discardableResult
    static func importScript(from source: URL, fileManager: FileManager = .default) throws -> ScriptItem {
        let accessing = source.startAccessingSecurityScopedResource()
        defer { if accessing { source.stopAccessingSecurityScopedResource() } }

        guard let normalized = normalizedFileName(source.lastPathComponent) else {
            throw ScriptLibraryError.invalidFileName(source.lastPathComponent)
        }
        let directory = try prepareDirectory(fileManager: fileManager)
        let destination = uniqueDestination(for: normalized, in: directory, fileManager: fileManager)

        do {
            try fileManager.copyItem(at: source, to: destination)
        } catch {
            throw ScriptLibraryError.copyFailed(error.localizedDescription)
        }

        post(.scriptLibraryChanged)
        return ScriptItem(fileName: destination.lastPathComponent, url: destination, isBuiltIn: false)
    }

    @discardableResult
    static func createScript(named candidate: String, fileManager: FileManager = .default) throws -> ScriptItem {
        guard let normalized = normalizedFileName(candidate) else {
            throw ScriptLibraryError.invalidFileName(candidate)
        }
        let directory = try prepareDirectory(fileManager: fileManager)
        let destination = directory.appendingPathComponent(normalized)
        guard !fileManager.fileExists(atPath: destination.path) else {
            throw ScriptLibraryError.alreadyExists(normalized)
        }
        do {
            try Data().write(to: destination, options: .atomic)
        } catch {
            throw ScriptLibraryError.writeFailed(error.localizedDescription)
        }

        post(.scriptLibraryChanged)
        return ScriptItem(fileName: normalized, url: destination, isBuiltIn: false)
    }

    static func readText(fileName: String) -> String? {
        guard let item = scriptItem(named: fileName) else { return nil }
        return try? String(contentsOf: item.url, encoding: .utf8)
    }

    static func writeText(_ text: String, fileName: String, fileManager: FileManager = .default) throws {
        guard let item = scriptItem(named: fileName) else {
            throw ScriptLibraryError.notFound(fileName)
        }
        guard !item.isBuiltIn else {
            throw ScriptLibraryError.readOnlyBuiltIn(fileName)
        }
        do {
            try text.write(to: item.url, atomically: true, encoding: .utf8)
        } catch {
            throw ScriptLibraryError.writeFailed(error.localizedDescription)
        }
        post(.scriptLibraryChanged)
    }

    static func deleteScript(fileName: String, fileManager: FileManager = .default) throws {
        guard let item = scriptItem(named: fileName) else {
            throw ScriptLibraryError.notFound(fileName)
        }
        guard !item.isBuiltIn else {
            throw ScriptLibraryError.readOnlyBuiltIn(fileName)
        }
        do {
            try fileManager.removeItem(at: item.url)
        } catch {
            throw ScriptLibraryError.writeFailed(error.localizedDescription)
        }
        removeAssignments(toScript: item.fileName)
        post(.scriptLibraryChanged)
    }

    /// Creates an editable copy (`name-copy.js`) of any script, including a
    /// read-only built-in.
    @discardableResult
    static func duplicateScript(named fileName: String, fileManager: FileManager = .default) throws -> ScriptItem {
        guard let item = scriptItem(named: fileName) else {
            throw ScriptLibraryError.notFound(fileName)
        }
        let data: Data
        do {
            data = try Data(contentsOf: item.url)
        } catch {
            throw ScriptLibraryError.copyFailed(error.localizedDescription)
        }

        let directory = try prepareDirectory(fileManager: fileManager)
        let nsName = item.fileName as NSString
        let base = nsName.deletingPathExtension
        let ext = nsName.pathExtension.isEmpty ? "js" : nsName.pathExtension
        var candidate = "\(base)-copy.\(ext)"
        var index = 2
        while fileManager.fileExists(atPath: directory.appendingPathComponent(candidate).path) {
            candidate = "\(base)-copy \(index).\(ext)"
            index += 1
        }

        let destination = directory.appendingPathComponent(candidate)
        do {
            try data.write(to: destination, options: .atomic)
        } catch {
            throw ScriptLibraryError.writeFailed(error.localizedDescription)
        }

        post(.scriptLibraryChanged)
        return ScriptItem(fileName: candidate, url: destination, isBuiltIn: false)
    }

    private static func uniqueDestination(for fileName: String, in directory: URL, fileManager: FileManager) -> URL {
        let direct = directory.appendingPathComponent(fileName)
        guard fileManager.fileExists(atPath: direct.path) else { return direct }

        let nsName = fileName as NSString
        let base = nsName.deletingPathExtension
        let ext = nsName.pathExtension.isEmpty ? "js" : nsName.pathExtension
        var index = 2
        while true {
            let candidate = directory.appendingPathComponent("\(base) (\(index)).\(ext)")
            if !fileManager.fileExists(atPath: candidate.path) { return candidate }
            index += 1
        }
    }

    // MARK: - Per-app assignments

    /// `[bundle identifier: script file name]`. Stored in UserDefaults under
    /// `BundleScriptMap`, the same key StikDebug uses.
    static func assignmentMap(defaults: UserDefaults = .standard) -> [String: String] {
        assignmentLock.lock()
        defer { assignmentLock.unlock() }
        let raw = defaults.dictionary(forKey: assignmentKey) as? [String: String] ?? [:]
        return raw.compactMapValues { normalizedFileName($0) }
    }

    /// `[bundle identifier: app display name]` for assignments made by this
    /// version. Used only to disambiguate URL requests; absent for older
    /// assignments, which are trusted by bundle ID as before.
    static func assignmentNameMap(defaults: UserDefaults = .standard) -> [String: String] {
        assignmentLock.lock()
        defer { assignmentLock.unlock() }
        return defaults.dictionary(forKey: assignmentNameKey) as? [String: String] ?? [:]
    }

    static func assignedScriptName(for bundleID: String, defaults: UserDefaults = .standard) -> String? {
        assignmentMap(defaults: defaults)[bundleID]
    }

    /// Pass `nil` to remove the assignment and return the app to automatic
    /// selection.
    static func assignScript(
        fileName: String?,
        to bundleID: String,
        appName: String? = nil,
        defaults: UserDefaults = .standard
    ) {
        assignmentLock.lock()
        var map = assignmentMap(defaults: defaults)
        var names = defaults.dictionary(forKey: assignmentNameKey) as? [String: String] ?? [:]
        if let fileName, let normalized = normalizedFileName(fileName) {
            map[bundleID] = normalized
            if let appName, !appName.isEmpty {
                names[bundleID] = appName
            }
        } else {
            map.removeValue(forKey: bundleID)
            names.removeValue(forKey: bundleID)
        }
        defaults.set(map, forKey: assignmentKey)
        defaults.set(names, forKey: assignmentNameKey)
        assignmentLock.unlock()
        post(.scriptAssignmentsChanged)
    }

    static func removeAssignments(toScript fileName: String, defaults: UserDefaults = .standard) {
        assignmentLock.lock()
        var map = assignmentMap(defaults: defaults)
        let countBefore = map.count
        map = map.filter { $0.value != fileName }
        guard map.count != countBefore else {
            assignmentLock.unlock()
            return
        }
        var names = defaults.dictionary(forKey: assignmentNameKey) as? [String: String] ?? [:]
        names = names.filter { map[$0.key] != nil }
        defaults.set(names, forKey: assignmentNameKey)
        defaults.set(map, forKey: assignmentKey)
        assignmentLock.unlock()
        post(.scriptAssignmentsChanged)
    }

    static func assignments(forScript fileName: String, defaults: UserDefaults = .standard) -> [String] {
        assignmentMap(defaults: defaults)
            .filter { $0.value == fileName }
            .map(\.key)
            .sorted()
    }

    // MARK: - Resolution

    /// The script StosDebug should run for an app:
    ///
    /// 1. the user's explicit assignment, if it still exists on disk;
    /// 2. otherwise the built-in automatic script for the app name;
    /// 3. otherwise universal.js.
    ///
    /// A stale assignment (file deleted outside the app) is removed so the app
    /// goes back to automatic selection.
    static func resolvedScript(forBundleID bundleID: String, appName: String) -> ResolvedScript {
        if let assigned = assignedScriptName(for: bundleID) {
            if let resolved = assignedResolvedScript(fileName: assigned) {
                return resolved
            }
            // The assigned file disappeared or became unreadable; clear the
            // stale entry and fall back to automatic selection.
            assignScript(fileName: nil, to: bundleID)
        }

        let automatic = Scripts.getScriptFromName(appName)
        return ResolvedScript(script: automatic, fileName: automatic.name, source: .automatic)
    }

    /// Resolution for `stosdebug://enableJIT` URLs.
    ///
    /// LiveContainer sends its *own* bundle ID together with the guest app's
    /// display name. So an assignment is only used by bundle ID when:
    ///   * the assignment predates the name map (legacy, trust bundle ID), or
    ///   * the recorded app name matches the requested app name.
    /// Otherwise an assignment recorded for the requested app name is used,
    /// and if there is none the automatic map decides.
    static func resolvedURLScript(forBundleID bundleID: String, appName: String) -> ResolvedScript {
        let snapshot = assignmentSnapshot()
        let assignments = snapshot.scripts
        let names = snapshot.names

        if let assigned = assignments[bundleID], let recordedName = names[bundleID] {
            if recordedName.caseInsensitiveCompare(appName) == .orderedSame {
                if let resolved = assignedResolvedScript(fileName: assigned) {
                    return resolved
                }
                assignScript(fileName: nil, to: bundleID)
            }
        } else if let assigned = assignments[bundleID] {
            // Legacy assignment without a recorded name: trust the bundle ID.
            if let resolved = assignedResolvedScript(fileName: assigned) {
                return resolved
            }
            assignScript(fileName: nil, to: bundleID)
        }

        // Guest-app fallback: find an assignment recorded for this app name.
        // Try every same-name entry so one stale entry cannot shadow a valid
        // one; stale entries are cleared like the bundle-ID path above.
        let sameNameAssignments = assignments.filter { key, _ in
            guard let recordedName = names[key] else { return false }
            return recordedName.caseInsensitiveCompare(appName) == .orderedSame
        }
        for (assignedBundleID, assignedFile) in sameNameAssignments {
            if let resolved = assignedResolvedScript(fileName: assignedFile) {
                return resolved
            }
            assignScript(fileName: nil, to: assignedBundleID)
        }

        let automatic = Scripts.getScriptFromName(appName)
        return ResolvedScript(script: automatic, fileName: automatic.name, source: .automatic)
    }

    private static func assignedResolvedScript(fileName: String) -> ResolvedScript? {
        guard let item = scriptItem(named: fileName) else { return nil }
        return ResolvedScript(
            script: Scripts.custom(name: item.fileName, url: item.url),
            fileName: item.fileName,
            source: .assigned
        )
    }

    static func automaticScriptName(forAppName appName: String) -> String {
        Scripts.getScriptFromName(appName).name
    }

    /// Reads `BundleScriptMap` and `BundleScriptAppNames` under one lock so URL
    /// resolution sees a consistent pair.
    private static func assignmentSnapshot(defaults: UserDefaults = .standard) -> (scripts: [String: String], names: [String: String]) {
        assignmentLock.lock()
        defer { assignmentLock.unlock() }
        let raw = defaults.dictionary(forKey: assignmentKey) as? [String: String] ?? [:]
        let scripts = raw.compactMapValues { normalizedFileName($0) }
        let names = defaults.dictionary(forKey: assignmentNameKey) as? [String: String] ?? [:]
        return (scripts, names)
    }

    // MARK: - Notifications

    /// Deliver notifications on the main thread when the caller is a background
    /// JIT/setup thread, so SwiftUI observers can update state safely.
    private static func post(_ name: Notification.Name) {
        if Thread.isMainThread {
            NotificationCenter.default.post(name: name, object: nil)
        } else {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: name, object: nil)
            }
        }
    }
}
