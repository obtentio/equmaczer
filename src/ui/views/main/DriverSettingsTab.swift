// equmaczer — modified by obtentio, 2026. Based on work Copyright (C) Christophe Knage and contributors. Licensed under the GNU GPL v3 (see LICENSE).
import SwiftUI

// MARK: - Driver

struct DriverSettingsTab: View {
    @EnvironmentObject var store: EqumaczerStore
    @StateObject private var driverManager = DriverManager.shared
    @State private var page: String
    @State private var showUninstallConfirm = false
    @State private var showHALPermissionDeniedAlert = false

    init(initialPage: String = "Setup") {
        _page = State(initialValue: initialPage)
    }

    /// Whether the driver lacks shared memory capability
    private var driverNeedsUpdate: Bool {
        driverManager.isReady && !driverManager.hasSharedMemoryCapability()
    }

    private func requestHALCapture() async {
        let granted = await store.requestMicPermissionAndSwitchToHALCapture()
        if !granted {
            await MainActor.run { showHALPermissionDeniedAlert = true }
        }
    }

    private func updateCaptureMode(_ newMode: CaptureMode) {
        if newMode == .halInput {
            Task { await requestHALCapture() }
        } else {
            store.captureMode = newMode
        }
    }

    @ViewBuilder
    private var setupSection: some View {
        SettingsSectionHeader(title: "Virtual Audio Driver")

        contentView
            .padding(.vertical, 12)

        if driverManager.isInstalling {
            installationProgress
        }

        if let error = driverManager.installError {
            installationError(error)
        }

        SettingsSectionHeader(title: "Capture Mode")

        captureMethodRow

        SettingsRow(label: "Active route", caption: "The route actually running — the watchdog moves it when a route hears nothing") {
            Text(store.routingCoordinator.currentCaptureMode?.displayName ?? "—")
                .font(.eqT2Medium)
                .foregroundStyle(Color.eqG95)
        }

        if let notice = store.routingCoordinator.captureFallbackNotice {
            Text(notice)
                .font(.eqT2)
                .foregroundStyle(Color.eqG60)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 8)
        }
    }

    @ViewBuilder
    private var safetySection: some View {
        SettingsSectionHeader(title: "Speaker Guard")

        Text("On whenever the EQ runs. A true-peak ceiling at −1 dBTP sits after the EQ, pulling boosted peaks down before they can slam the output stage or a small speaker. Bypass and Compare Flat turn it off together with the EQ — a flat comparison is a true flat. For the built-in speakers there is also a guard correction in the correction panel: it cuts the deep lows small drivers cannot reproduce, and is staged as a preview before it is kept.")
            .font(.eqT2)
            .foregroundStyle(Color.eqG60)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.bottom, 8)

        SettingsSectionHeader(title: "What We Leave Behind")

        Text("The driver lives at /Library/Audio/Plug-Ins/HAL/equmaczer.driver, loaded by coreaudiod whether or not the app runs — plus the previous version’s driver if it is still there. Uninstall removes both, moves the default sound device to a real device first if one of ours holds it, and restarts coreaudiod.\n\nUninstall does not touch your data: presets in ~/Library/Application Support/equmaczer/Presets (presets saved by the previous version are moved there automatically), and settings, corrections and hearing adjustments in the app's preferences. Deleting the app and that folder removes everything.")
            .font(.eqT2)
            .foregroundStyle(Color.eqG60)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.bottom, 8)
    }

    private func installationError(_ error: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Color.eqG95)
            Text(error)
                .foregroundStyle(Color.eqG95)
                .font(.caption)
            Spacer()
            Button {
                driverManager.installError = nil
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(Color.eqG60)
            }
            .buttonStyle(.plain)
        }
        .padding(.bottom, 8)
    }

    private var captureMethodRow: some View {
        SettingsRow(label: "Method", caption: captureCaption) {
            Picker("Method", selection: Binding(
                get: { store.effectiveCaptureMode },
                set: updateCaptureMode
            )) {
                Text("Process Tap").tag(CaptureMode.processTap)
                Text("Shared Memory").tag(CaptureMode.sharedMemory)
                Text("HAL Input").tag(CaptureMode.halInput)
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .frame(width: 220)
            .disabled(store.manualModeEnabled)
            .opacity(store.manualModeEnabled ? 0.5 : 1.0)
        }
    }

    private func sampleRateRow(_ sampleRate: Double) -> some View {
        HStack(spacing: 8) {
            Text("Sample Rate")
                .font(.caption)
                .foregroundStyle(Color.eqG60)
            Text("\(Int(sampleRate).formatted()) Hz")
                .font(.eqT2Medium)
                .foregroundStyle(Color.eqG95)
        }
    }

    private var installationProgress: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text("Please wait...")
                .font(.caption)
                .foregroundStyle(Color.eqG60)
        }
        .padding(.bottom, 8)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Picker("Driver section", selection: $page) {
                Text("Setup").tag("Setup")
                Text("Signal").tag("Signal")
                Text("Health").tag("Health")
                Text("Activity").tag("Activity")
                Text("Safety and files").tag("Safety")
            }.pickerStyle(.segmented).padding(.bottom, 12)
            if page == "Setup" {
                setupSection
            }
            if page == "Signal" {
                ProcessingProofSection(store: store, meterStore: store.meterStore)
            }
            if page == "Health" {
                PipelineHealthSection(store: store)
            }
            if page == "Activity" {
                ActivitySection(journal: store.activityJournal)
            }
            if page == "Safety" {
                safetySection
            }
            Spacer(minLength: 0)
        }
        .alert("Uninstall Driver", isPresented: $showUninstallConfirm) {
            Button("Cancel", role: .cancel) { }
            Button("Uninstall", role: .destructive) {
                Task { await uninstallDriver() }
            }
        } message: {
            Text("Removes the equmaczer driver and the previous version’s driver if present. If either is your default sound device, the default moves to a real device first, and coreaudiod restarts. Your presets and settings are kept.")
        }
        .alert("Permission Required", isPresented: $showHALPermissionDeniedAlert) {
            microphoneSettingsButtons
        } message: {
            Text("HAL Input capture requires microphone permission.\n\nOpen System Settings to enable it.")
        }
    }

    @ViewBuilder private func driverStatus(_ title: String, colour: Color) -> some View {
        Circle().fill(colour).frame(width: 8, height: 8)
        Text(title).font(.eqT2).fontWeight(.medium).foregroundStyle(Color.eqG95)
    }

    private func uninstallDriver() async {
        do { try await driverManager.uninstallDriver() }
        catch { driverManager.installError = error.localizedDescription }
    }

    private func installDriver() async {
        do { try await driverManager.installDriver() }
        catch { driverManager.installError = error.localizedDescription }
    }

    private func installButton(_ title: String) -> some View {
        Button(title) {
            Task { await installDriver() }
        }
        .buttonStyle(.borderedProminent)
        .disabled(driverManager.isInstalling)
    }

    private var uninstallButton: some View {
        Button("Uninstall", role: .destructive) { showUninstallConfirm = true }
            .disabled(driverManager.isInstalling)
            .buttonStyle(.bordered)
    }

    private var captureCaption: String {
        if store.manualModeEnabled {
            return "Capture mode is not available in manual mode."
        }
        if driverNeedsUpdate {
            return "Using HAL Input because your driver version doesn't support shared memory. Update the driver to enable Shared Memory."
        }
        return "Process Tap needs no driver; it asks for audio-capture permission. Shared Memory needs the driver, no microphone permission, no indicator. HAL Input needs permission and shows the microphone indicator."
    }

    @ViewBuilder
    private var contentView: some View {
        switch driverManager.status {
        case .notInstalled:
            notInstalledView
        case .installed(let version):
            installedView(version: version)
        case .needsUpdate(let current, let bundled):
            needsUpdateView(current: current, bundled: bundled)
        case .error(let message):
            errorView(message: message)
        }
    }

    private var notInstalledView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                driverStatus("Driver not installed", colour: .eqG80)
                Spacer()
                installButton("Install Driver")
            }
            Text("Install the driver to route audio through the equaliser.")
                .font(.caption)
                .foregroundStyle(Color.eqG60)
        }
    }

    private func installedView(version: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                driverStatus("Driver installed", colour: .eqG95)
                Text("v\(version)")
                    .font(.eqT2Medium)
                    .foregroundStyle(Color.eqG60)
                Spacer()
                uninstallButton
            }
            if let sampleRate = driverManager.driverSampleRate {
                sampleRateRow(sampleRate)
            }
            Text("The driver is ready to use.")
                .font(.caption)
                .foregroundStyle(Color.eqG60)
        }
    }

    private func needsUpdateView(current: String, bundled: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                driverStatus("Update available", colour: .eqG80)
                Text(current == bundled ? "v\(current) — older build" : "v\(current) → v\(bundled)")
                    .font(.eqT2Medium)
                    .foregroundStyle(Color.eqG60)
                Spacer()
                installButton("Update Driver")

                uninstallButton
            }
            Text(updateMessage(for: current, bundled: bundled))
                .font(.caption)
                .foregroundStyle(Color.eqG60)
        }
    }

    /// Minimum driver version that supports shared memory capture.
    private static let sharedMemoryMinVersion = "1.1.0"

    /// Returns the appropriate update message based on the installed version.
    /// Versions below 1.1.0 don't support shared memory capture.
    private func updateMessage(for currentVersion: String, bundled: String) -> String {
        if currentVersion == bundled {
            return "The installed driver carries the same version number but predates this build of the app — it still runs under the driver's old identity. Update to replace it with the driver this app ships."
        }
        if currentVersion.compare(Self.sharedMemoryMinVersion, options: .numeric) == .orderedAscending {
            return "The current installed version does not support the \"Shared Memory\" capture mode. Update for improved audio routing without requiring microphone permission."
        } else {
            return "A newer version is available. Update to get the latest features and fixes."
        }
    }

    private func errorView(message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                driverStatus("Error", colour: .eqG95)
                Spacer()
                Button("Retry") {
                    driverManager.checkInstallationStatus()
                }
                .buttonStyle(.borderedProminent)
            }
            Text(message)
                .font(.caption)
                .foregroundStyle(Color.eqG60)
        }
    }
}
