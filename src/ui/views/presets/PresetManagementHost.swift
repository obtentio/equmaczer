// equmaczer — modified by obtentio, 2026. Based on work Copyright (C) Christophe Knage and contributors. Licensed under the GNU GPL v3 (see LICENSE).
import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Preset Toolbar

/// Presents the existing preset sheets and file panels for both menu surfaces.
struct PresetManagementHost: View {
    @EnvironmentObject private var management: PresetManagementState
    @EnvironmentObject var store: EqumaczerStore
    @State private var showingSaveSheet = false
    @State private var showingImportWarning = false
    @State private var showingEasyEffectsImportWarning = false
    @State private var showingREWImport = false
    @State private var importWarnings: [String] = []
    @State private var presetToRename: PresetRenameItem?

    struct PresetRenameItem: Identifiable {
        let id = UUID()
        let name: String
    }

    private var easyEffectsWarning: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Limited Functionality")
                .font(.headline)

            easyEffectsLimitations

            easyEffectsWarningActions
        }
        .padding()
        .frame(width: 500)
    }

    private var easyEffectsWarningActions: some View {
        HStack {
            Spacer()
            Button("Cancel") {
                showingEasyEffectsImportWarning = false
            }
            .keyboardShortcut(.cancelAction)

            Button("Continue") {
                showingEasyEffectsImportWarning = false
                importEasyEffectsPreset()
            }
            .keyboardShortcut(.defaultAction)
        }
    }

    private var easyEffectsLimitations: some View {
        Text("""
        Importing from EasyEffects has limitations:

        • Only the equalizer bands are imported
        • Filter mode (RLC BT/MT, etc.) and slope (x1, x2, x4) are not supported
        • Per-channel (split) EQ is not supported - mono EQ is used
        • Non-EQ plugins (compressor, limiter, reverb) are not imported
        • Input/output gain and some band settings may differ slightly

        The imported preset will only contain the equalizer bands.
        """)
    }

    var body: some View {
        Color.clear
        .onChange(of: management.request?.id, initial: true) { _, _ in
            handleRequest()
        }
        .sheet(isPresented: $showingSaveSheet) {
            SavePresetSheet()
        }
        .sheet(item: $presetToRename) { item in
            SavePresetSheet(existingName: item.name)
        }
        .alert("Import Warnings", isPresented: $showingImportWarning) {
            Button("OK") {}
        } message: {
            Text(importWarnings.joined(separator: "\n"))
        }
        .sheet(isPresented: $showingEasyEffectsImportWarning) {
            easyEffectsWarning
        }
        .sheet(isPresented: $showingREWImport) {
            REWImportSheet()
        }
    }

    private func handleRequest() {
        guard let request = management.request else { return }
        management.request = nil
        switch request.action {
        case .new: store.createNewPreset()
        case .saveAs: showingSaveSheet = true
        case .save:
            saveCurrentPreset()
        case .rename:
            if let name = request.presetName { presetToRename = PresetRenameItem(name: name) }
        case .delete:
            if let name = request.presetName { store.deletePresetUndoable(named: name) }
        case .importNative: importNativePreset()
        case .importREW: importREWPreset()
        case .importEasyEffects: showingEasyEffectsImportWarning = true
        case .exportNative, .exportEasyEffects, .exportREW:
            exportRequestedPreset(request)
        }
    }

    private func saveCurrentPreset() {
        guard store.presetManager.selectedPresetName != nil && store.presetManager.isModified else {
            showingSaveSheet = true
            return
        }
        do { try store.updateCurrentPreset() } catch { showingSaveSheet = true }
    }

    private func exportRequestedPreset(_ request: PresetManagementRequest) {
        guard let name = request.presetName, let preset = store.presetManager.preset(named: name) else { return }
        switch request.action {
        case .exportNative: exportNativePreset(preset)
        case .exportEasyEffects: exportEasyEffectsPreset(preset)
        default: exportREWPreset(preset)
        }
    }

    private func showFileError(_ title: String, error: Error) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        alert.runModal()
    }

    private func importURL(types: [UTType], message: String) -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = types
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = message
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return url
    }

    private func exportURL(type: UTType, filename: String, message: String) -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [type]
        panel.nameFieldStringValue = filename
        panel.message = message
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return url
    }

    // MARK: - Import/Export

    private func importNativePreset() {
        guard let url = importURL(types: [.init(filenameExtension: Preset.fileExtension)!], message: "Select a preset file to import") else { return }
        do {
            let preset = try store.presetManager.importPreset(from: url)
            store.loadPreset(preset)
        } catch {
            // Show error alert
            showFileError("Import Failed", error: error)
        }
    }

    private func exportNativePreset(_ preset: Preset) {
        guard let url = exportURL(type: .init(filenameExtension: Preset.fileExtension)!, filename: preset.filename, message: "Export preset") else { return }
        do {
            try store.presetManager.exportPreset(preset, to: url)
        } catch {
            showFileError("Export Failed", error: error)
        }
    }

    private func importEasyEffectsPreset() {
        guard let url = importURL(types: [.json], message: "Select an EasyEffects preset file") else { return }
        do {
            let result = try EasyEffectsImporter.importPreset(from: url)
            try store.presetManager.savePreset(result.preset)
            store.loadPreset(result.preset)

            if !result.warnings.isEmpty {
                importWarnings = result.warnings
                showingImportWarning = true
            }
        } catch {
            showFileError("Import Failed", error: error)
        }
    }

    private func exportREWPreset(_ preset: Preset) {
        let stereo = preset.settings.channelMode == "stereo"
        let channels = stereo ? [preset.settings.leftBands, preset.settings.rightBands] : [preset.settings.leftBands]
        for (index, bands) in channels.enumerated() {
            guard exportREWChannel(bands, preset: preset, index: index, stereo: stereo) else { return }
        }
    }

    private func exportREWChannel(_ bands: [PresetBand], preset: Preset, index: Int, stereo: Bool) -> Bool {
        let suffix = stereo ? (index == 0 ? "-left" : "-right") : ""
        guard let url = exportURL(type: .plainText, filename: preset.metadata.name + suffix + ".txt",
            message: "Export REW filters\(stereo ? (index == 0 ? " — left ear" : " — right ear") : ""). Global gains stay in the native preset.") else { return false }
        do {
            try REWExporter.export(bands: Array(bands.prefix(preset.settings.activeBandCount)))
                .write(to: url, atomically: true, encoding: .utf8)
        } catch {
            let alert = NSAlert()
            alert.messageText = "Export failed"
            alert.informativeText = error.localizedDescription
            alert.runModal()
            return false
        }
        return true
    }

    private func importREWPreset() {
        showingREWImport = true
    }

    private func exportEasyEffectsPreset(_ preset: Preset) {
        guard let url = exportURL(type: .json, filename: EasyEffectsExporter.filename(for: preset), message: "Export to EasyEffects format") else { return }
        do {
            try EasyEffectsExporter.export(preset, to: url)
        } catch {
            showFileError("Export Failed", error: error)
        }
    }
}
