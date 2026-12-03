// equmaczer — modified by obtentio, 2026. Based on work Copyright (C) Christophe Knage and contributors. Licensed under the GNU GPL v3 (see LICENSE).
import AppKit
import Combine
import SwiftUI

// MARK: - Menu Section Helper

struct MenuSection<Content: View>: View {
    let title: String
    let content: () -> Content

    init(title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)

            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Preset Picker

/// A picker for selecting presets, with modified indicator.
struct PresetPicker: View {
    @EnvironmentObject var store: EqumaczerStore

    var body: some View {
        HStack(spacing: 4) {
            Menu {
                PresetMenuContentView()
            } label: {
                PresetMenuLabelView()
            }
            ModifiedIndicator()
        }
    }
}

// MARK: - Compact Preset Picker (for Menu Bar)

/// A compact preset picker suitable for the menu bar popover.
struct CompactPresetPicker: View {
    var body: some View {
        PresetPicker()
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

// MARK: - Modified Indicator

/// A small indicator showing that the current preset has been modified.
struct ModifiedIndicator: View {
    @EnvironmentObject var store: EqumaczerStore
    
    private var viewModel: PresetViewModel { PresetViewModel(store: store) }

    var body: some View {
        if viewModel.isModified {
            Circle()
                .fill(Color.eqG80)
                .frame(width: 8, height: 8)
        }
    }
}

// MARK: - Preset Menu Helpers

struct PresetMenuLabelView: View {
    @EnvironmentObject var store: EqumaczerStore
    
    private var viewModel: PresetViewModel { PresetViewModel(store: store) }

    var body: some View {
        Text(viewModel.currentPresetName)
            .lineLimit(1)
    }
}

struct PresetMenuContentView: View {
    @EnvironmentObject var store: EqumaczerStore
    
    private var viewModel: PresetViewModel { PresetViewModel(store: store) }

    var body: some View {
        if !viewModel.hasPresets {
            Text("No presets")
                .foregroundStyle(.secondary)
        } else {
            if !store.presetManager.builtInPresets.isEmpty {
                presetSection(title: "Built-in Presets", presets: store.presetManager.builtInPresets)
            }

            if !store.presetManager.userPresets.isEmpty {
                presetSection(title: "Custom Presets", presets: store.presetManager.userPresets)
            }
        }

        Divider()
    }

    @ViewBuilder
    private func presetSection(title: String, presets: [Preset]) -> some View {
        Section(title) {
            ForEach(presets) { preset in
                presetRow(for: preset)
            }
        }
    }

    @ViewBuilder
    private func presetRow(for preset: Preset) -> some View {
        Button {
            store.loadPreset(preset)
        } label: {
            HStack {
                Text(preset.metadata.name)
                if preset.metadata.name == viewModel.selectedPresetName {
                    Image(systemName: "checkmark")
                }
            }
        }
    }
}

// MARK: - Save Preset Sheet

/// A sheet for saving a new preset or renaming an existing one.
struct SavePresetSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var store: EqumaczerStore

    @State private var presetName: String = ""
    @State private var errorMessage: String?
    @FocusState private var isNameFieldFocused: Bool

    let isRenaming: Bool
    let existingName: String?

    init(existingName: String? = nil) {
        self.existingName = existingName
        self.isRenaming = existingName != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(isRenaming ? "Rename Preset" : "Save Preset")
                .font(.caption)

            TextField("Preset Name", text: $presetName)
                .textFieldStyle(.roundedBorder)
                .focused($isNameFieldFocused)
                .onSubmit(save)

            if let error = errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(Color.eqG95)
            }

            presetSheetActions(title: isRenaming ? "Rename" : "Save", disabled: presetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, cancel: { dismiss() }, confirm: save)
        }
        .padding(20)
        .frame(width: 300)
        .onAppear {
            if let name = existingName ?? store.presetManager.selectedPresetName { presetName = name }
            isNameFieldFocused = true
        }
    }

    private func save() {
        let trimmedName = presetName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            errorMessage = "Please enter a preset name"
            return
        }

        do {
            if isRenaming, let oldName = existingName {
                // Renaming existing preset
                try store.presetManager.renamePreset(from: oldName, to: trimmedName)
            } else {
                // Save creates a new preset or overwrites the existing one.
                try store.saveCurrentAsPreset(named: trimmedName)
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - REW Import Sheet

/// Unified sheet for importing REW presets with support for linked or stereo mode.
/// Uses a segmented control to switch between modes.
struct REWImportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var store: EqumaczerStore

    @State private var importMode: ImportMode = .linked
    @State private var linkedFileURL: URL?
    @State private var leftFileURL: URL?
    @State private var rightFileURL: URL?
    @State private var presetName: String = ""
    @State private var errorMessage: String?
    @State private var importWarnings: [String] = []
    @State private var showingImportWarnings = false
    @FocusState private var nameFieldFocused: Bool

    enum ImportMode: String, CaseIterable {
        case linked = "Linked"
        case stereo = "Stereo"
    }

    private var modePicker: some View {
        // Centered segmented control
        HStack {
            Spacer()
            Picker("", selection: $importMode) {
                ForEach(ImportMode.allCases, id: \.self) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Spacer()
        }
        .onChange(of: importMode) { _, _ in
            linkedFileURL = nil
            leftFileURL = nil
            rightFileURL = nil
        }
    }

    private var modeControls: some View {
        // Container with background for segmented control + descriptions
        VStack(alignment: .leading, spacing: 12) {
            modePicker

            modeDescription("Linked mode:", detail: "Same EQ settings applied to both channels")
            modeDescription("Stereo mode:", detail: "Separate EQ settings for left and right channels")
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.gray.opacity(0.1))
        )
    }

    @ViewBuilder
    private var fileSelection: some View {
        if importMode == .linked {
            // Linked mode: single file picker
            fileRow(label: "File:", fileURL: $linkedFileURL)
        } else {
            // Stereo mode: two file pickers
            fileRow(label: "Left:", fileURL: $leftFileURL)
            fileRow(label: "Right:", fileURL: $rightFileURL)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Import REW Preset")
                .font(.headline)

            modeControls

            fileSelection

            // Preset name input
            HStack {
                Text("Preset Name:")
                    .frame(width: 80, alignment: .leading)
                TextField("Enter preset name", text: $presetName)
                    .textFieldStyle(.roundedBorder)
                    .focused($nameFieldFocused)
            }

            // Error message
            if let error = errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(Color.eqG95)
            }

            presetSheetActions(title: "Create Preset", disabled: !canCreatePreset, cancel: { dismiss() }, confirm: createPreset)
        }
        .padding([.top, .bottom], 20)
        .padding([.leading, .trailing], 40)
        .frame(width: 450)
        .onAppear {
            nameFieldFocused = true
        }
        .alert("Import Warnings", isPresented: $showingImportWarnings) {
            Button("OK") {
                dismiss()
            }
        } message: {
            Text(importWarnings.joined(separator: "\n"))
        }
    }

    private func modeDescription(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.subheadline)
                .fontWeight(.medium)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var canCreatePreset: Bool {
        let nameValid = !presetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if importMode == .linked {
            return nameValid && linkedFileURL != nil
        }
        return nameValid && leftFileURL != nil && rightFileURL != nil
    }

    @ViewBuilder
    private func fileRow(label: String, fileURL: Binding<URL?>) -> some View {
        HStack {
            Text(label)
                .frame(width: 80, alignment: .leading)
            Button(fileURL.wrappedValue?.lastPathComponent ?? "Select File...") {
                chooseFile(for: fileURL)
            }
            .buttonStyle(.bordered)
            if fileURL.wrappedValue != nil {
                Button(action: { fileURL.wrappedValue = nil }) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func chooseFile(for fileURL: Binding<URL?>) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.init(filenameExtension: "txt")!]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Select a REW filter settings file"

        if panel.runModal() == .OK, let url = panel.url {
            fileURL.wrappedValue = url
            // Auto-fill preset name from first file selected
            if presetName.isEmpty { presetName = url.deletingPathExtension().lastPathComponent }
        }
    }

    private func importedSettings() throws -> PresetSettings? {
        if importMode == .linked {
            guard let fileURL = linkedFileURL else { return nil }
            let result = try REWImporter.importBands(from: fileURL)

            let settings = PresetSettings(leftBands: result.bands, rightBands: result.bands)

            if !result.warnings.isEmpty { importWarnings = result.warnings }
            return settings
        } else {
            guard let leftURL = leftFileURL, let rightURL = rightFileURL else { return nil }
            let leftResult = try REWImporter.importBands(from: leftURL)
            let rightResult = try REWImporter.importBands(from: rightURL)

            let settings = PresetSettings(channelMode: "stereo", leftBands: leftResult.bands, rightBands: rightResult.bands)

            importWarnings = leftResult.warnings + rightResult.warnings
            return settings
        }
    }

    private func createPreset() {
        let trimmedName = presetName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            errorMessage = "Please enter a preset name"
            return
        }

        do {
            guard let settings = try importedSettings() else { return }

            let preset = Preset(metadata: PresetMetadata(name: trimmedName), settings: settings)

            try store.presetManager.savePreset(preset)
            store.loadPreset(preset)

            if !importWarnings.isEmpty {
                showingImportWarnings = true
            } else {
                dismiss()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

@MainActor
private func presetSheetActions(title: String, disabled: Bool, cancel: @escaping () -> Void, confirm: @escaping () -> Void) -> some View {
    HStack {
        Spacer()
        Button("Cancel", action: cancel)
            .keyboardShortcut(.escape, modifiers: [])
        Button(title, action: confirm)
            .keyboardShortcut(.return, modifiers: [])
            .buttonStyle(.borderedProminent)
            .disabled(disabled)
    }
}
