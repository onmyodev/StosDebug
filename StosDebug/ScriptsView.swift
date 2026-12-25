//
//  ScriptsView.swift
//  StosDebug
//
//  Bottom-tab script management:
//    * import, create, edit, duplicate and delete custom .js scripts
//    * read-only preview of the bundled StikDebug scripts
//    * per-app script assignment picker (automatic selection stays the default)
//

import SwiftUI
import UniformTypeIdentifiers

fileprivate struct ScriptAlertInfo: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

// MARK: - Scripts tab

struct ScriptsView: View {
    @State private var scripts: [ScriptItem] = []
    @State private var showImporter = false
    @State private var showNewScriptAlert = false
    @State private var newScriptName = ""
    @State private var pendingDelete: ScriptItem?
    @State private var alertInfo: ScriptAlertInfo?

    private var builtInScripts: [ScriptItem] { scripts.filter(\.isBuiltIn) }
    private var customScripts: [ScriptItem] { scripts.filter { !$0.isBuiltIn } }

    private var scriptContentTypes: [UTType] {
        var types: [UTType] = [.plainText, .sourceCode]
        if let js = UTType(filenameExtension: "js") { types.insert(js, at: 0) }
        return types
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "wand.and.stars")
                            .font(.title3)
                            .foregroundStyle(.tint)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Automatic selection is still the default")
                                .font(.subheadline.weight(.medium))
                            Text("Apps without an assignment keep using StosDebug's built-in map. Assigning a script only overrides the script for that app.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("Automatic")
                }

                Section {
                    if customScripts.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Label("No custom scripts yet", systemImage: "doc.badge.plus")
                                .foregroundStyle(.secondary)
                            Text("Import a .js file from Files, or create one and edit it here.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button {
                                showImporter = true
                            } label: {
                                Label("Import Script…", systemImage: "square.and.arrow.down")
                            }
                            .padding(.top, 2)
                        }
                        .padding(.vertical, 4)
                    } else {
                        ForEach(customScripts) { script in
                            NavigationLink {
                                ScriptEditorView(item: script)
                            } label: {
                                scriptRow(script)
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    pendingDelete = script
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                            .contextMenu {
                                Button {
                                    duplicate(script)
                                } label: {
                                    Label("Duplicate", systemImage: "doc.on.doc")
                                }
                                Button(role: .destructive) {
                                    pendingDelete = script
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                    }
                } header: {
                    Text("My Scripts")
                } footer: {
                    Text("Custom scripts live in Documents/scripts and can be assigned to any app. Editing one here affects every app using it.")
                }

                Section {
                    ForEach(builtInScripts) { script in
                        NavigationLink {
                            ScriptEditorView(item: script)
                        } label: {
                            scriptRow(script)
                        }
                        .contextMenu {
                            Button {
                                duplicate(script)
                            } label: {
                                Label("Duplicate", systemImage: "doc.on.doc")
                            }
                        }
                    }
                } header: {
                    Text("Built-in Scripts")
                } footer: {
                    Text("Built-ins are read-only. Open one and tap Duplicate to make an editable copy. They are copied from the app bundle into Documents/scripts on first launch.")
                }
            }
            .navigationTitle("Scripts")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        showNewScriptAlert = true
                    } label: {
                        Label("New Script", systemImage: "plus")
                    }
                    Button {
                        showImporter = true
                    } label: {
                        Label("Import Script", systemImage: "square.and.arrow.down")
                    }
                }
            }
            .onAppear(perform: reload)
            .onReceive(NotificationCenter.default.publisher(for: .scriptLibraryChanged)) { _ in reload() }
            .onReceive(NotificationCenter.default.publisher(for: .scriptAssignmentsChanged)) { _ in reload() }
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: scriptContentTypes,
                allowsMultipleSelection: true
            ) { result in
                handleImport(result)
            }
            .alert("New Script", isPresented: $showNewScriptAlert) {
                TextField("filename.js", text: $newScriptName)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                Button("Create") { createScript() }
                Button("Cancel", role: .cancel) { newScriptName = "" }
            } message: {
                Text("Creates an empty .js file in My Scripts.")
            }
            .alert(
                "Delete Script?",
                isPresented: Binding(
                    get: { pendingDelete != nil },
                    set: { if !$0 { pendingDelete = nil } }
                ),
                presenting: pendingDelete
            ) { script in
                Button("Delete", role: .destructive) { delete(script) }
                Button("Cancel", role: .cancel) { pendingDelete = nil }
            } message: { script in
                Text("Delete \(script.fileName)? Apps assigned to it will go back to automatic selection.")
            }
            .alert(item: $alertInfo) { info in
                Alert(
                    title: Text(info.title),
                    message: Text(info.message),
                    dismissButton: .default(Text("OK"))
                )
            }
        }
    }

    // MARK: Row

    @ViewBuilder
    private func scriptRow(_ script: ScriptItem) -> some View {
        let assignedCount = ScriptLibrary.assignments(forScript: script.fileName).count
        HStack {
            Label(script.fileName, systemImage: script.isBuiltIn ? "doc.text" : "doc.text.fill")
            Spacer()
            if assignedCount > 0 {
                Text("\(assignedCount) assigned")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Actions

    private func reload() {
        scripts = ScriptLibrary.listScripts()
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            alertInfo = ScriptAlertInfo(title: "Import Failed", message: error.localizedDescription)
        case .success(let urls):
            var imported: [String] = []
            var failures: [String] = []
            for url in urls {
                do {
                    let item = try ScriptLibrary.importScript(from: url)
                    imported.append(item.fileName)
                } catch {
                    failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
                }
            }
            reload()
            if failures.isEmpty {
                alertInfo = ScriptAlertInfo(
                    title: imported.count == 1 ? "Script Imported" : "Scripts Imported",
                    message: imported.joined(separator: "\n")
                )
            } else {
                var message = failures.joined(separator: "\n")
                if !imported.isEmpty {
                    message = "Imported: \(imported.joined(separator: ", "))\n\n" + message
                }
                alertInfo = ScriptAlertInfo(title: "Import Finished with Errors", message: message)
            }
        }
    }

    private func createScript() {
        var candidate = newScriptName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { return }
        if !candidate.lowercased().hasSuffix(".js") { candidate += ".js" }

        do {
            let item = try ScriptLibrary.createScript(named: candidate)
            newScriptName = ""
            reload()
            alertInfo = ScriptAlertInfo(title: "Created", message: "\(item.fileName) was created in My Scripts.")
        } catch {
            alertInfo = ScriptAlertInfo(title: "Could Not Create Script", message: error.localizedDescription)
        }
    }

    private func delete(_ script: ScriptItem) {
        do {
            try ScriptLibrary.deleteScript(fileName: script.fileName)
            pendingDelete = nil
            reload()
        } catch {
            pendingDelete = nil
            alertInfo = ScriptAlertInfo(title: "Could Not Delete Script", message: error.localizedDescription)
        }
    }

    private func duplicate(_ script: ScriptItem) {
        do {
            let copy = try ScriptLibrary.duplicateScript(named: script.fileName)
            reload()
            alertInfo = ScriptAlertInfo(title: "Duplicated", message: "Created \(copy.fileName) in My Scripts.")
        } catch {
            alertInfo = ScriptAlertInfo(title: "Could Not Duplicate Script", message: error.localizedDescription)
        }
    }
}

// MARK: - Editor

struct ScriptEditorView: View {
    let item: ScriptItem

    @State private var text: String = ""
    @State private var loaded = false
    @State private var alertInfo: ScriptAlertInfo?

    private var isReadOnly: Bool { item.isBuiltIn }

    var body: some View {
        Group {
            if isReadOnly {
                VStack(alignment: .leading, spacing: 0) {
                    Label("Built-in script — read-only. Tap Duplicate to edit a copy.", systemImage: "lock")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal)
                        .padding(.top, 8)
                    ScrollView {
                        Text(text)
                            .font(.system(.footnote, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Duplicate") { duplicate() }
                    }
                }
            } else {
                TextEditor(text: $text)
                    .font(.system(.footnote, design: .monospaced))
                    .autocorrectionDisabled(true)
                    .textInputAutocapitalization(.never)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Save") { save() }
                        }
                    }
            }
        }
        .navigationTitle(item.fileName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .onAppear {
            guard !loaded else { return }
            text = ScriptLibrary.readText(fileName: item.fileName) ?? ""
            loaded = true
        }
        .alert(item: $alertInfo) { info in
            Alert(
                title: Text(info.title),
                message: Text(info.message),
                dismissButton: .default(Text("OK"))
            )
        }
    }

    private func save() {
        do {
            try ScriptLibrary.writeText(text, fileName: item.fileName)
            alertInfo = ScriptAlertInfo(title: "Saved", message: item.fileName)
        } catch {
            alertInfo = ScriptAlertInfo(title: "Could Not Save Script", message: error.localizedDescription)
        }
    }

    private func duplicate() {
        do {
            let copy = try ScriptLibrary.duplicateScript(named: item.fileName)
            alertInfo = ScriptAlertInfo(
                title: "Duplicated",
                message: "Created \(copy.fileName) in My Scripts. You can edit it from the Scripts tab."
            )
        } catch {
            alertInfo = ScriptAlertInfo(title: "Could Not Duplicate Script", message: error.localizedDescription)
        }
    }
}

// MARK: - Per-app picker

struct ScriptPickerView: View {
    let app: SideApp

    @Environment(\.dismiss) private var dismiss
    @State private var scripts: [ScriptItem] = []
    @State private var selected: String?

    private var automaticName: String {
        ScriptLibrary.automaticScriptName(forAppName: app.name)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        assign(nil)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Automatic")
                                    .foregroundStyle(.primary)
                                Text("Uses \(automaticName) for \(app.name)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if selected == nil {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(.tint)
                            }
                        }
                    }
                } header: {
                    Text("Automatic")
                } footer: {
                    Text("Automatic keeps StosDebug's built-in script selection. Choosing a script below overrides it for this app only.")
                }

                Section {
                    ForEach(scripts) { script in
                        Button {
                            assign(script.fileName)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(script.fileName)
                                        .foregroundStyle(.primary)
                                    Text(script.isBuiltIn ? "Built-in" : "Custom")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if selected == script.fileName {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(.tint)
                                }
                            }
                        }
                    }
                } header: {
                    Text("Scripts")
                } footer: {
                    Text(app.bundleIdentifier)
                        .font(.caption2)
                }
            }
            .navigationTitle(app.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear(perform: reload)
            .onReceive(NotificationCenter.default.publisher(for: .scriptLibraryChanged)) { _ in reload() }
        }
    }

    private func reload() {
        scripts = ScriptLibrary.listScripts()
        selected = ScriptLibrary.assignedScriptName(for: app.bundleIdentifier)
    }

    private func assign(_ fileName: String?) {
        ScriptLibrary.assignScript(fileName: fileName, to: app.bundleIdentifier, appName: app.name)
        selected = fileName
        dismiss()
    }
}
