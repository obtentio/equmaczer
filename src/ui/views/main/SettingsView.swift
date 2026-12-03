// equmaczer — modified by obtentio, 2026. Based on work Copyright (C) Christophe Knage and contributors. Licensed under the GNU GPL v3 (see LICENSE).
import SwiftUI

/// Every entry point uses the same categories and pane implementations.
struct SettingsView: View {
    var body: some View { SettingsArrangementView() }
}

// MARK: - Shared pane pieces

/// A pane's title line: oversized mono title, primary ink, rule
/// beneath — the v2 replacement for sheet-title typography.
struct SettingsPaneTitle: View {
    let title: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.eqT4)
                .foregroundStyle(Color.eqG95)
            Rectangle()
                .fill(Color.eqG20)
                .frame(height: 1)
        }
        .padding(.bottom, 16)
    }
}

/// A mono section label with a hairline under it.
struct SettingsSectionHeader: View {
    let title: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .bayLabel()
            Rectangle()
                .fill(Color.eqG20)
                .frame(height: 1)
        }
    }
}

/// One settings row: label and optional caption on the left, the
/// control on the right.
struct SettingsRow<Control: View>: View {
    let label: String
    var caption: String? = nil
    @ViewBuilder let control: Control

    private var rowLabel: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.eqT2Medium)
                .foregroundStyle(Color.eqG95)
            if let caption {
                Text(caption)
                    .font(.eqT0)
                    .foregroundStyle(Color.eqG60)
            }
        }
    }

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            rowLabel
            Spacer()
            control
        }
        .padding(.vertical, 10)
    }
}

// MARK: - Display

struct DisplaySettingsTab: View {
    @EnvironmentObject var store: EqumaczerStore
    @State private var showDriverRequiredAlert = false
    @State private var showPermissionDeniedAlert = false

    private enum Mode {
        case automatic
        case manual
    }

    private func requestManualMode() async {
        let granted = await store.switchToManualMode()
        if !granted { showPermissionDeniedAlert = true }
    }

    private func updateRoutingMode(_ newValue: Mode) {
        switch newValue {
        case .automatic:
            if !DriverManager.shared.isReady {
                showDriverRequiredAlert = true
                return
            }
            store.switchToAutomaticMode()
        case .manual:
            Task { await requestManualMode() }
        }

    }

    private var bandwidthPicker: some View {
        Picker("Format", selection: $store.bandwidthDisplayMode) {
            ForEach(BandwidthDisplayMode.allCases, id: \.self) { mode in
                Text(mode.displayName).tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(width: 300)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {

            SettingsSectionHeader(title: "Recordings")
            RecordingMicrophonePicker(store: store).padding(.bottom, 14)

            SettingsSectionHeader(title: "Device selection mode")

            SettingsRow(label: "Routing mode", caption: "Automatic follows macOS Sound settings. Manual needs microphone permission.") {
                Picker("Mode", selection: Binding(
                    get: { store.manualModeEnabled ? Mode.manual : Mode.automatic },
                    set: updateRoutingMode
                )) {
                    Text("Automatic").tag(Mode.automatic)
                    Text("Manual").tag(Mode.manual)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 300)
            }

            SettingsSectionHeader(title: "Bandwidth display")
                .padding(.top, 14)

            SettingsRow(label: "Band width shows as", caption: "Q Factor is a precision value — higher is narrower. Octaves are musical intervals — higher is wider.") {
                bandwidthPicker
            }

            SettingsSectionHeader(title: "Telemetry")
                .padding(.top, 14)

            SettingsRow(label: "Level meters", caption: "Input and output bars with true-peak readouts in the main window.") {
                PolarityToggle(isOn: store.meterStore.metersEnabled) {
                    store.meterStore.metersEnabled.toggle()
                }
            }

            SettingsRow(label: "Live spectrum", caption: "Real-time output spectrum behind the EQ curve.") {
                PolarityToggle(isOn: store.spectrumEnabled) {
                    store.spectrumEnabled.toggle()
                }
            }

            Spacer()
        }
        .alert("Driver Required", isPresented: $showDriverRequiredAlert) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("Automatic mode requires the virtual audio driver. Please install it from the Driver pane in Settings.")
        }
        .alert("Permission Required", isPresented: $showPermissionDeniedAlert) {
            microphoneSettingsButtons
        } message: {
            Text("Manual mode requires microphone permission.\n\nOpen System Settings to enable it.")
        }
    }
}

// MARK: - About

struct AboutTab: View {
    @EnvironmentObject var store: EqumaczerStore
    @StateObject private var driverManager = DriverManager.shared
    @State private var showingLegal = false

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
    }

    private var buildVersion: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—"
    }

    private var driverVersion: String? {
        switch driverManager.status {
        case .installed(let version): version
        case .needsUpdate(let current, _): current
        default: nil
        }
    }

    private var aboutHeader: some View {
        HStack(spacing: 14) {
            DotArcMark(cell: 6)
                .padding(4)
                .overlay(
                    Rectangle()
                        .strokeBorder(Color.eqG20, lineWidth: 1)
                )
            VStack(alignment: .leading, spacing: 3) {
                Text("equmaczer")
                    .font(.eqT4)
                    .foregroundStyle(Color.eqG95)
                Text("Version \(appVersion) (\(buildVersion))")
                    .font(.eqT2)
                    .foregroundStyle(Color.eqG80)
                Text("Owner: obtentio")
                    .font(.eqT2)
                    .foregroundStyle(Color.eqG60)
                if let version = driverVersion {
                    Text("Driver version: \(version)")
                        .font(.eqT2)
                        .foregroundStyle(Color.eqG60)
                }
            }
            Spacer()
        }
        .padding(.bottom, 14)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {

            aboutHeader

            SettingsSectionHeader(title: "Credits")

            SettingsRow(label: "Developer") {
                Text("obtentio")
                    .font(.eqT2Medium)
                    .foregroundStyle(Color.eqG95)
            }

            SettingsSectionHeader(title: "Legal")
                .padding(.top, 14)

            SettingsRow(label: "Open Source Acknowledgements") {
                Button("View") { showingLegal = true }
                    .buttonStyle(.plain)
                    .font(.eqT1)
                    .foregroundStyle(Color.eqG00)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.eqG95)
            }

            Spacer()

            Text("© obtentio")
                .font(.eqT0)
                .foregroundStyle(Color.eqG60)
                .frame(maxWidth: .infinity)
        }
        .sheet(isPresented: $showingLegal) {
            LegalAcknowledgementsView()
        }
    }
}

@MainActor @ViewBuilder
var microphoneSettingsButtons: some View {
    Button("Open System Settings") {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }
    Button("Cancel", role: .cancel) { }
}
