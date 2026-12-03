import SwiftUI

enum DevicePickerLayout {
    case horizontal
    case vertical
}

struct DevicePickerView: View {
    var layout: DevicePickerLayout = .horizontal

    var body: some View {
        switch layout {
        case .horizontal:
            horizontalLayout
        case .vertical:
            verticalLayout
        }
    }

    private var horizontalLayout: some View {
        HStack(spacing: 16) {
            InputDevicePickerView(layout: .horizontal)
            OutputDevicePickerView(layout: .horizontal)
        }
    }

    private var verticalLayout: some View {
        VStack(alignment: .leading, spacing: 8) {
            InputDevicePickerView(layout: .vertical)
            OutputDevicePickerView(layout: .vertical)
        }
    }
}

struct InputDevicePickerView: View {
    enum Layout { case horizontal, vertical }
    @EnvironmentObject var store: EqumaczerStore
    var layout: Layout

    /// View model for device selection.
    private var viewModel: RoutingViewModel { RoutingViewModel(store: store) }

    var body: some View {
        DeviceSelectionPicker(title: "Input", layout: layout == .horizontal ? .horizontal : .vertical,
            devices: viewModel.inputDevices, deviceName: viewModel.inputDeviceName,
            selection: $store.selectedInputDeviceID, selectedID: viewModel.selectedInputDeviceID,
            onSelect: viewModel.selectInputDevice)
    }
}

struct OutputDevicePickerView: View {
    enum Layout { case horizontal, vertical }
    @EnvironmentObject var store: EqumaczerStore
    var layout: Layout

    /// View model for device selection.
    private var viewModel: RoutingViewModel { RoutingViewModel(store: store) }

    var body: some View {
        DeviceSelectionPicker(title: "Output", layout: layout == .horizontal ? .horizontal : .vertical,
            devices: viewModel.outputDevices, deviceName: viewModel.outputDeviceName,
            selection: $store.selectedOutputDeviceID, selectedID: viewModel.selectedOutputDeviceID,
            onSelect: viewModel.selectOutputDevice)
    }
}

private struct DeviceSelectionPicker: View {
    let title: String
    let layout: DevicePickerLayout
    let devices: [AudioDevice]
    let deviceName: String
    @Binding var selection: String?
    let selectedID: String?
    let onSelect: (String) -> Void

    var body: some View {
        switch layout {
        case .horizontal: horizontalLayout
        case .vertical: verticalLayout
        }
    }

    private var horizontalLayout: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Picker(title, selection: selectionBinding) {
                ForEach(devices) { device in Text(device.displayName).tag(device.uid) }
            }
            .labelsHidden()
            .frame(width: 180)
        }
    }

    private var verticalLayout: some View {
        HStack {
            Text(title).font(.subheadline).foregroundStyle(.secondary)
            Spacer()
            Menu {
                Section { Text("Select \(title)") }
                Section {
                    ForEach(devices) { device in
                        Button { onSelect(device.uid) } label: { deviceLabel(device) }
                    }
                }
            } label: { Text(deviceName) }
        }
    }

    private func deviceLabel(_ device: AudioDevice) -> some View {
        HStack {
            Text(device.displayName)
            if selectedID == device.uid {
                Spacer()
                Image(systemName: "checkmark")
            }
        }
    }

    private var selectionBinding: Binding<String> {
        Binding { selection ?? "" } set: { selection = $0.isEmpty ? nil : $0 }
    }
}
