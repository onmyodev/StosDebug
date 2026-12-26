//
//  ContentView.swift
//  StosDebug
//
//  Created by Stossy11 on 27/3/2026.
//

import SwiftUI
import UniformTypeIdentifiers
import UIKit


struct ContentView: View {
    @State var showingScript: Bool = false
    @StateObject var deviceManager: DeviceManager = .shared
    @StateObject var languageManager = LanguageManager.shared
    
    var body: some View {
        TabView {
            Tab(L10n.string("Apps"), systemImage: "square.stack.3d.up") {
                AppView(showingScript: $showingScript, isMounted: $deviceManager.isMounted)
            }
            
            Tab(L10n.string("Scripts"), systemImage: "doc.text") {
                ScriptsView()
            }
    
            Tab(L10n.string("Settings"), systemImage: "gear") {
                SettingsView(deviceManager: deviceManager)
            }
    
        }
        .environment(\.locale, languageManager.locale)
        .onOpenURL { url in
            switch url.host {
            case "enableJIT":
                Task {
                    while deviceManager.adapter == nil {
                        try? await Task.sleep(nanoseconds: 50_000_000)
                    }
                    
                    try? await Task.sleep(nanoseconds: 50_000_000)
                
                    let decoder = URLQueryDecoder()
                    
                    guard let params = try? decoder.decode(EnableJIT.self, from: url) else {
                        print("unable to decode")
                        return
                    }
                
                    var shouldLaunchApp: Bool = false
                    if params.pid != nil {
                        shouldLaunchApp = params.relaunchApp ?? true
                    }
                    
                    if ProcessInfo.processInfo.hasTXM {
                        showingScript = true
                        
                        if let script = params.scriptData {
                            _ = deviceManager.startDebugApp(bundleID: params.bundleId, pid: params.pid, forcePID: params.forcePID ?? false, launchApp: shouldLaunchApp, useScript: true, script: Scripts.custom(name: params.appName.lowercased(), data: script))
                        } else {
                            let resolved = ScriptLibrary.resolvedURLScript(forBundleID: params.bundleId, appName: params.appName)
                            ConnectionLog.log("enableJIT URL: using \(resolved.source == .assigned ? "assigned" : "automatic") script \(resolved.fileName) for \(params.appName)")
                            _ = deviceManager.startDebugApp(bundleID: params.bundleId, pid: params.pid, forcePID: params.forcePID ?? false, launchApp: shouldLaunchApp, useScript: true, script: resolved.script)
                        }
                    } else {
                        _ = deviceManager.startDebugApp(bundleID: params.bundleId, pid: params.pid, forcePID: params.forcePID ?? false, launchApp: shouldLaunchApp)
                    }
                }
            default:
                break
            }
        }
    }
}

struct TextDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }
    
    var text: String
    
    init(text: String = "") {
        self.text = text
    }
    
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents,
                let string = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.text = string
    }
 
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        let data = text.data(using: .utf8)!
        return FileWrapper(regularFileWithContents: data)
    }
}

// Port is 49152 from what jackson said

enum AppsMode: String, CaseIterable, Identifiable {
    case jit
    case allApps

    var id: String { rawValue }

    var title: String {
        switch self {
        case .jit: return L10n.string("JIT")
        case .allApps: return L10n.string("All Apps")
        }
    }
}

struct AppBadge {
    let text: String
    let systemImage: String
    let tinted: Bool
}

struct AppView: View {
    @State var thread: Thread?
    @State var apps: [SideApp] = []
    @State var allApps: [SideApp] = []
    @State var logs: [String] = []
    @Binding var showingScript: Bool
    @Binding var isMounted: DeviceError  // Updated to DeviceError
    @State private var isLoadingApps: Bool = false
    @State private var scriptAssignments: [String: String] = ScriptLibrary.assignmentMap()
    @State private var scriptPickerApp: SideApp?
    @State private var mode: AppsMode = .jit
    @State private var searchText: String = ""
    @State private var hasAttemptedStart = false
    @State private var loadedConnectionID: UUID?
    @State private var appLoadGeneration = 0
    @AppStorage("metalHUDEnabled") private var metalHUDEnabled = false
    @ObservedObject private var languageManager = LanguageManager.shared
    
    @ObservedObject private var deviceManager = DeviceManager.shared
    
    private var sourceApps: [SideApp] {
        mode == .jit ? apps : allApps
    }
    
    private var filteredApps: [SideApp] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return sourceApps }
        return sourceApps.filter {
            $0.name.localizedCaseInsensitiveContains(query)
                || $0.bundleIdentifier.localizedCaseInsensitiveContains(query)
        }
    }
    
    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker(L10n.string("Apps Mode"), selection: $mode) {
                    ForEach(AppsMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 8)
                .accessibilityLabel(L10n.string("Apps Mode"))
                
                Divider()
                
                ScrollView {
                    LazyVStack {
                        ForEach(filteredApps) { app in
                            HStack(spacing: 0) {
                                AppListRow(app: app, badge: badge(for: app))
                                    .padding()
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        switch mode {
                                        case .jit:
                                            enableJIT(for: app)
                                        case .allApps:
                                            launchApp(for: app)
                                        }
                                    }
                                
                                if mode == .jit {
                                    Menu {
                                        Button {
                                            scriptPickerApp = app
                                        } label: {
                                            Label("Assign Script…", systemImage: "doc.text")
                                        }
                                        
                                        if scriptAssignments[app.bundleIdentifier] != nil {
                                            Button(role: .destructive) {
                                                ScriptLibrary.assignScript(fileName: nil, to: app.bundleIdentifier)
                                            } label: {
                                                Label("Use Automatic Script", systemImage: "arrow.uturn.backward")
                                            }
                                        }
                                    } label: {
                                        Image(systemName: "ellipsis.circle")
                                            .font(.title3)
                                            .frame(width: 40, height: 44)
                                            .contentShape(Rectangle())
                                    }
                                    .padding(.trailing, 8)
                                }
                            }
                            
                            if app.id != filteredApps.last?.id {
                                Divider()
                            }
                        }
                    }
                }
                .overlay(alignment: .center) {
                    emptyState
                }
                .sheet(item: $scriptPickerApp) { app in
                    ScriptPickerView(app: app)
                }
            }
            .navigationTitle(L10n.string("Apps"))
            .navigationBarTitleDisplayMode(.inline)
            .searchable(
                text: $searchText,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: Text(L10n.string("Search apps…"))
            )
        }
        .sheet(isPresented: $showingScript) {
            LogsView()
        }
        .onReceive(NotificationCenter.default.publisher(for: .scriptAssignmentsChanged)) { _ in
            scriptAssignments = ScriptLibrary.assignmentMap()
        }
        .onReceive(NotificationCenter.default.publisher(for: .scriptLibraryChanged)) { _ in
            scriptAssignments = ScriptLibrary.assignmentMap()
        }
        .onChange(of: deviceManager.connectionID) { _, newID in
            guard let newID, newID != loadedConnectionID else { return }
            loadApps()
        }
        .onAppear() {
            if FileManager.default.fileExists(atPath: deviceManager.pairingFileURL.path) {
                startTunnel()
            } else {
                FileImporterManager.shared.importFiles(types: [.item], allowMultiple: false) { result in
                    switch result {
                    case .success(let urls):
                        let url = urls.first!
                        let securityScoped = url.startAccessingSecurityScopedResource()
                        defer { if securityScoped {  url.stopAccessingSecurityScopedResource() }}
                        
                        let pairingURL = deviceManager.pairingFileURL
                        
                        if FileManager.default.fileExists(atPath: pairingURL.path) {
                            try? FileManager.default.removeItem(at: pairingURL)
                        }
                        
                        do {
                            try FileManager.default.copyItem(at: url, to: pairingURL)
                        } catch {
                            Alert.showSyncAlert(title: L10n.string("Failed to copy pairing file"), message: error.localizedDescription) { _ in }
                        }
                        
                    
                        startTunnel()
                    case .failure:
                        break
                    }
                }
            }
        }
    }
    
    @ViewBuilder
    private var emptyState: some View {
        if deviceManager.isTunnelConnecting && sourceApps.isEmpty {
            VStack(spacing: 12) {
                ProgressView()
                Text("Connecting…")
                    .foregroundStyle(.secondary)
            }
        } else if isLoadingApps && sourceApps.isEmpty {
            VStack(spacing: 12) {
                ProgressView()
                Text("Connecting…")
                    .foregroundStyle(.secondary)
            }
        } else if mode == .jit, case .failure(let issue) = deviceManager.isMounted {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.largeTitle)
                    .foregroundStyle(.orange)
                Text(issue)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
                Button("Retry") { startTunnel(forceFresh: true) }
                    .buttonStyle(.borderedProminent)
            }
            .padding()
        } else if hasAttemptedStart && deviceManager.adapter == nil {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.largeTitle)
                    .foregroundStyle(.orange)
                Text(deviceManager.isMounted.failureReason ?? L10n.string("Not connected"))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
                Button("Retry") { startTunnel(forceFresh: true) }
                    .buttonStyle(.borderedProminent)
            }
            .padding()
        } else if !hasAttemptedStart {
            EmptyView()
        } else if sourceApps.isEmpty {
            Text("No Apps")
        } else if filteredApps.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text(L10n.format("No apps match \"%@\".", searchText))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
            }
            .padding()
        }
    }
    
    private func badge(for app: SideApp) -> AppBadge {
        switch mode {
        case .jit:
            if let assigned = scriptAssignments[app.bundleIdentifier] {
                return AppBadge(text: L10n.format("Script: %@", assigned), systemImage: "doc.text.fill", tinted: true)
            }
            return AppBadge(
                text: L10n.format("Auto: %@", Scripts.getScriptFromName(app.name).name),
                systemImage: "wand.and.stars",
                tinted: false
            )
        case .allApps:
            if metalHUDEnabled {
                return AppBadge(text: L10n.string("Launch with Metal HUD"), systemImage: "speedometer", tinted: true)
            }
            return AppBadge(text: L10n.string("Open App"), systemImage: "arrow.up.forward.app", tinted: false)
        }
    }
    
    private func startTunnel(forceFresh: Bool = false) {
        hasAttemptedStart = true
        isLoadingApps = true
        Task.detached(priority: .userInitiated) {
            do {
                try await deviceManager.setupTunnel(forceFresh: forceFresh)
                await MainActor.run {
                    // installTunnel already started the persistent DDI check /
                    // mount. Load apps for the new connection; automatic
                    // reconnects arrive through .onChange(of: connectionID).
                    if self.loadedConnectionID != deviceManager.connectionID {
                        self.loadApps()
                    }
                }
            } catch {
                await MainActor.run {
                    isLoadingApps = false
                }
            }
        }
    }
    
    private func loadApps() {
        let connectionID = deviceManager.connectionID
        appLoadGeneration += 1
        let generation = appLoadGeneration
        loadedConnectionID = connectionID
        guard connectionID != nil else {
            isLoadingApps = false
            return
        }
        isLoadingApps = true
        Task.detached(priority: .userInitiated) {
            let categories = try? await DeviceManager.shared.listAppCategories()
            await MainActor.run {
                guard self.appLoadGeneration == generation else { return }
                let newApps = (categories?.debuggable ?? []).sorted { lhs, rhs in
                    let order = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
                    if order != .orderedSame { return order == .orderedAscending }
                    return lhs.bundleIdentifier < rhs.bundleIdentifier
                }
                let newAllApps = (categories?.all ?? []).sorted { lhs, rhs in
                    let order = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
                    if order != .orderedSame { return order == .orderedAscending }
                    return lhs.bundleIdentifier < rhs.bundleIdentifier
                }
                self.apps = newApps
                self.allApps = newAllApps
                self.isLoadingApps = false
            }
        }
    }
    
    private func launchApp(for app: SideApp) {
        guard deviceManager.adapter != nil else {
            Alert.showSyncAlert(
                title: L10n.string("Unable to Launch App"),
                message: L10n.string("StosDebug is not connected to the device yet. Wait for the tunnel to connect, then try again."),
                actions: []
            ) { _ in }
            return
        }
        
        Thread.detachNewThread {
            if let error = deviceManager.launchApp(bundleID: app.bundleIdentifier) {
                DispatchQueue.main.async {
                    Alert.showSyncAlert(
                        title: L10n.string("Unable to Launch App"),
                        message: error,
                        actions: []
                    ) { _ in }
                }
            }
        }
    }
    
    private func enableJIT(for app: SideApp) {
        if deviceManager.isMounted != .success {
            Alert.showSyncAlert(title: L10n.string("DDI is not mounted"), message: L10n.string("Please go into settings and mount the Developer Disk Image."), actions: []) { _ in }
            return
        }
        
        Thread.detachNewThread {
            if ProcessInfo.processInfo.hasTXM {
                let resolved = ScriptLibrary.resolvedScript(forBundleID: app.bundleIdentifier, appName: app.name)
                ConnectionLog.log("Using \(resolved.source == .assigned ? "assigned" : "automatic") script \(resolved.fileName) for \(app.name)")
                
                _ = deviceManager.startDebugApp(bundleID: app.bundleIdentifier, useScript: true, script: resolved.script) { viewModel in
                    DispatchQueue.main.async {
                        showingScript = true
                    }
                }
            } else {
                _ = deviceManager.startDebugApp(bundleID: app.bundleIdentifier)
            }
        }
    }
    
}

struct SettingsView: View {

    @AppStorage("alwaysRunScripts") var alwaysRunScripts = false
    @AppStorage("preferLocalDevVPN") var preferLocalDevVPN = false
    @AppStorage("metalHUDEnabled") var metalHUDEnabled = false
    @AppStorage(KeepAliveMethod.storageKey) private var keepAliveMethodRaw = KeepAliveMethod.silentAudio.rawValue
    @ObservedObject var deviceManager: DeviceManager
    @ObservedObject private var languageManager = LanguageManager.shared
    private var pairingURL: URL { deviceManager.pairingFileURL }
    private var hasPairingFile: Bool { FileManager.default.fileExists(atPath: pairingURL.path) }
    
    private var pairingFileSummary: String? {
        let url = deviceManager.pairingFileURL
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return (try? PairingRecord.load(from: url))?.formatSummary ?? L10n.string("Unrecognized pairing file")
    }
    
    var body: some View {
        List {
            Section {
                Picker("Language", selection: $languageManager.language) {
                    ForEach(AppLanguage.allCases) { language in
                        Text(language.displayName).tag(language)
                    }
                }
            } header: {
                Text("Language")
            } footer: {
                Text("Changes apply immediately. System-provided pickers such as the Files browser follow the device language.")
            }
            
            Section {
                Button(hasPairingFile ? L10n.string("Replace Pairing File") : L10n.string("Import Pairing File")) {
                    FileImporterManager.shared.importFiles(types: [.item], allowMultiple: false) { result in
                        switch result {
                        case .success(let urls):
                            let url = urls.first!
                            let securityScoped = url.startAccessingSecurityScopedResource()
                            defer { if securityScoped {  url.stopAccessingSecurityScopedResource() }}
                            
                            
                            if FileManager.default.fileExists(atPath: pairingURL.path) {
                                try? FileManager.default.removeItem(at: pairingURL)
                            }
                            
                            do {
                                try FileManager.default.copyItem(at: url, to: pairingURL)
                            } catch {
                                Alert.showSyncAlert(title: L10n.string("Failed to copy pairing file"), message: error.localizedDescription) { _ in }
                            }
                            
                            Task.detached(priority: .userInitiated) {
                                do {
                                    try await deviceManager.setupTunnel(forceFresh: true)
                                } catch {
                                    _ = await Alert.showAlert(title: L10n.string("Failed to start tunnel"), message: error.localizedDescription)
                                }
                            }

                        case .failure:
                            break
                        }
                    }
                }
                
                Button(deviceManager.adapter == nil ? L10n.string("Start Tunnel") : L10n.string("Restart Tunnel")) {
                    Task.detached(priority: .userInitiated) {
                        do {
                            try await deviceManager.setupTunnel(forceFresh: true)
                        } catch {
                            _ = await Alert.showAlert(title: L10n.string("Failed to start tunnel"), message: error.localizedDescription)
                        }
                    }
                }
                .disabled(deviceManager.adapter == nil && deviceManager.isMounting == .loading)
                
                if deviceManager.isMounted != .success && deviceManager.isMounting != .loading {
                    HStack {
                        Button("Mount DDI") {
                            deviceManager.runMountDDI()
                        }
                        
                        if deviceManager.isMounted.isFailure {
                            Spacer()
                            
                            Button {
                                Alert.showSyncAlert(title: L10n.string("DDI failed to mount"), message: deviceManager.isMounted.failureReason ?? L10n.string("Unknown error"), hasCancel: false) { _ in}
                            } label: {
                                Image(systemName: "questionmark.circle")
                            }
                        }
                    }
                    

                } else if deviceManager.isMounting == .loading {
                    Text("DDI is currently mounting...")
                } else {
                    HStack {
                        Button("Mount DDI") {}
                            .disabled(true)
                        
                        Spacer()
                        
                        Button {
                            Alert.showSyncAlert(title: L10n.string("DDI is already mounted"), message: L10n.string("The Developer Disk Image is already mounted."), hasCancel: false) { _ in}
                        } label: {
                            Image(systemName: "questionmark.circle")
                        }
                    }
                }
                
            } footer: {
                Text(L10n.format(
                    "%@ [%@] | iOS %@ | %@ | %@ | %@",
                    UIDevice.modelName,
                    ProcessInfo.processInfo.hardwareIdentifier,
                    UIDevice.current.systemVersion,
                    ProcessInfo.processInfo.txmStatusText,
                    deviceManager.connectionStatusText,
                    deviceManager.mountStatusText
                ))
                Text("DDI files are cached in Documents/DDI and reused across launches. StosDebug selects the personalized or cryptex image for the connected device and mounts it automatically after each tunnel connection.")
            }
            
            Section {
                Toggle(isOn: $alwaysRunScripts) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Always Runs Scripts")
                        Text("Runs the TXM JIT script even when detection says this device is Non-TXM. Use this if enabling JIT only attaches and does not take effect.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                
                LabeledContent("TXM Detection", value: ProcessInfo.processInfo.txmStatusText)
                LabeledContent("Hardware", value: "\(ProcessInfo.processInfo.hardwareIdentifier) • iOS \(UIDevice.current.systemVersion)")
            } header: {
                Text("JIT Scripts")
            } footer: {
                Text("Detection follows StikDebug: iOS 27+ (except iPad8,11/12), or iOS 26 with iPhone14,2+/iPad14,5+ hardware. Always Runs Scripts bypasses the detection gate for every app; unrecognised apps use universal.js.")
            }
            
            Section {
                Toggle(isOn: $metalHUDEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Metal HUD")
                        Text("Adds Apple's Metal performance HUD to apps launched from StosDebug, including App Store apps.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Performance")
            } footer: {
                Text("Implemented with the MTL_HUD_ENABLED launch environment variable. The HUD appears only in apps launched while this is on; an already running app may be relaunched.")
            }
            
            Section {
                Toggle("Prefer LocalDevVPN", isOn: $preferLocalDevVPN)
                
                LabeledContent("Transport", value: deviceManager.connectionStatusText)
                
                if let pairingFileSummary {
                    LabeledContent("Pairing File", value: pairingFileSummary)
                }
            } header: {
                Text("Connection")
            } footer: {
                Text("When off, StosDebug tries a VPN-free direct connection first whenever the pairing file contains a classic lockdown record; this needs Wi-Fi or Personal Hotspot. If direct fails, or the file only has Remote Pairing credentials, it falls back to LocalDevVPN. Restart the tunnel after changing this setting.")
            }
            
            Section {
                Picker("Background Keep-Alive", selection: Binding(
                    get: { KeepAliveMethod(rawValue: keepAliveMethodRaw) ?? .silentAudio },
                    set: { newValue in
                        KeepAliveMethod.select(newValue)
                        // If selecting Background Location was refused, select()
                        // falls back to Silent Audio; show the effective method.
                        keepAliveMethodRaw = KeepAliveMethod.current.rawValue
                    }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Silent Audio")
                        Text("Uses silent audio to keep the tunnel running while StosDebug is in the background.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .tag(KeepAliveMethod.silentAudio)
                    
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Background Location")
                        Text("Uses low-accuracy location updates to keep the tunnel running while StosDebug is in the background.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .tag(KeepAliveMethod.backgroundLocation)
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } header: {
                Text("Background Keep-Alive")
            } footer: {
                Text("Keep-alive starts when the tunnel connects and is used only while StosDebug is in the background. Background Location needs Always permission; if it is denied, StosDebug falls back to Silent Audio.")
            }
        }
        .onAppear() {
            deviceManager.runCheckMounted(mountIfNeeded: true)
        }
    }
}


private extension DeviceManager {
    var mountStatusText: String {
        switch isMounted {
        case .none:      return L10n.string("Unknown")
        case .loading:   return L10n.string("Checking...")
        case .success:   return L10n.string("Mounted")
        case .notMounted: return L10n.string("Not Mounted")
        case .failure(let issue): return L10n.format("Error: %@", issue)
        }
    }
}

struct AppIcon: View {
    let app: SideApp
    @State var appIconData: Data?
    @State private var fetchTask: Task<Void, Never>?

    var body: some View {
        if let iconData = app.appIcon ?? appIconData, let uiImage = UIImage(data: iconData) {
            Image(uiImage: uiImage)
                .resizable()
                .scaledToFill()
                .clipShape(RoundedRectangle(cornerRadius: 15.0, style: .continuous))
                .clipped()
        } else {
            ZStack {
                Rectangle()
                    .foregroundStyle(.tertiary)
                ProgressView()
            }
            .clipShape(RoundedRectangle(cornerRadius: 15.0, style: .continuous))
            .onAppear {
                fetchTask = Task {
                    let data = await DeviceManager.shared.getAppIcon(bundleID: app.bundleIdentifier)
                    await MainActor.run {
                        appIconData = data
                    }
                }
            }
            .onDisappear {
                fetchTask?.cancel()
            }
        }
    }
}

struct LogsView: View {
    @State var logs: [String] = []
    @State var showScriptExport: Bool = false
    @State private var logsHash: Int = 0
    @ObservedObject private var languageManager = LanguageManager.shared
    let deviceManager = DeviceManager.shared
    @State var timer: Timer?
    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack {
                    ForEach(logs.indices, id: \.self) { index in
                        VStack {
                            HStack {
                                Text(logs[index])
                                Spacer()
                            }
                            if index != logs.count - 1 {
                                Divider()
                            }
                        }
                    }
                }
                .padding()
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Export") {
                        showScriptExport = true
                    }
                }
            }
            .navigationTitle(DeviceManager.shared.jsViewModel?.scriptName ?? L10n.string("Missing Script ViewModel"))
            .onAppear() {
                logs = DeviceManager.shared.jsViewModel?.logs ?? []
                timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
                    let newLogs = DeviceManager.shared.jsViewModel?.logs ?? []
                    let newHash = newLogs.joined().hashValue
                    if newHash != logsHash {
                        logsHash = newHash
                        let appended = Array(newLogs.dropFirst(logs.count))
                        if !appended.isEmpty {
                            logs.append(contentsOf: appended)
                        }
                    }
                }
            }
            .onDisappear() {
                timer?.invalidate()
            }
            .fileExporter(isPresented: $showScriptExport, document: TextDocument(text: logs.joined(separator: "\n"))) { _ in
                
            }
        }
    }
}

struct AppListRow: View {
    let app: SideApp
    var badge: AppBadge? = nil
    @ObservedObject private var languageManager = LanguageManager.shared


    var body: some View {
        HStack {
            AppIcon(app: app)
                .frame(width: 60, height: 60)
                .aspectRatio(1, contentMode: .fill)
                .padding(.leading)
                .padding(.trailing, 8)
            
            
            
            VStack(alignment: .leading, spacing: 4) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(app.name)
                        .font(.headline)
                }
                
                HStack(spacing: 4) {
                    Text(app.bundleIdentifier)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .font(.caption2)
                
                if let badge {
                    Label(badge.text, systemImage: badge.systemImage)
                        .font(.caption2)
                        .foregroundStyle(badge.tinted ? Color.accentColor : Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer()
            

        }
        .shadow(radius: 10)
    }
}

#Preview {
    ContentView()
}
