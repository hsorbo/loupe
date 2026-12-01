import SwiftUI

/// Collapsible group in the adjustments inspector, like the groups in
/// ToupTek's Windows software. Expansion is remembered per group.
struct InspectorGroup<Content: View>: View {
    let title: String
    let systemImage: String
    @ViewBuilder let content: Content
    @AppStorage private var isExpanded: Bool

    init(_ title: String, systemImage: String, expanded: Bool = false, @ViewBuilder content: () -> Content) {
        self.title = title
        self.systemImage = systemImage
        self.content = content()
        _isExpanded = AppStorage(wrappedValue: expanded, "group.\(title)")
    }

    var body: some View {
        Section {
            Button {
                withAnimation(.snappy) { isExpanded.toggle() }
            } label: {
                HStack {
                    Label(title, systemImage: systemImage)
                        .font(.headline)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            if isExpanded {
                content
            }
        }
    }
}

/// A slider over integer values. Rounds to whole numbers; the model snaps
/// values to the control's advertised step.
struct IntSlider: View {
    let value: Int
    let range: ClosedRange<Int>
    let onChange: (Int) -> Void

    var body: some View {
        if range.upperBound > range.lowerBound {
            Slider(
                value: Binding(get: { Double(value) }, set: { onChange(Int($0.rounded())) }),
                in: Double(range.lowerBound)...Double(range.upperBound)
            )
            .labelsHidden()
        } else {
            Text("Fixed").foregroundStyle(.secondary)
        }
    }
}

/// Title, slider and current value on one row.
struct ValueSlider: View {
    let title: String
    let value: Int
    let range: ClosedRange<Int>
    var note: String?
    let onChange: (Int) -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .lineLimit(1)
                .frame(width: 76, alignment: .leading)
            IntSlider(value: value, range: range, onChange: onChange)
                .controlSize(.small)
            Group {
                if let note {
                    Text(note)
                } else {
                    Text(value, format: .number)
                }
            }
            .font(.callout)
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .frame(width: 36, alignment: .trailing)
        }
    }
}

/// Slider for a direct control, with range and writability read from the camera.
struct DirectSlider: View {
    @Environment(AppModel.self) private var model
    let setting: DirectSetting
    var title: String?
    /// The camera is adjusting this value itself (e.g. auto white balance).
    var automatic = false

    var body: some View {
        if let state = model.controls[setting] {
            let enabled = state.writable && !automatic
            ValueSlider(title: title ?? setting.title, value: state.value, range: state.min...state.max,
                        note: enabled ? nil : "Auto") { model.set(setting, $0) }
                .disabled(!enabled)
                .help(enabled ? "Default \(state.default)" : "Controlled automatically by the camera")
        } else {
            LabeledContent(title ?? setting.title) { Text("—").foregroundStyle(.secondary) }
        }
    }
}

/// Slider for a write-only private control, within its accepted envelope.
struct PrivateSlider: View {
    @Environment(AppModel.self) private var model
    let setting: PrivateSetting
    var title: String?

    var body: some View {
        ValueSlider(title: title ?? setting.title, value: model.value(setting),
                    range: setting.range) { model.set(setting, $0) }
            .disabled(!model.hasControls)
    }
}

/// Segmented picker for a private mode register.
struct PrivatePicker: View {
    @Environment(AppModel.self) private var model
    let setting: PrivateSetting
    var title: String?
    /// Values to offer, with labels. Defaults to every value in the envelope.
    var options: [(Int, String)]?

    var body: some View {
        let options = options ?? setting.range.map { ($0, ModeLabels.label(setting, $0)) }
        Picker(title ?? setting.title, selection: Binding(
                get: { model.value(setting) },
                set: { model.set(setting, $0) }
            )) {
                ForEach(options, id: \.0) { value, label in
                    Text(label).tag(value)
                }
            }
        .pickerStyle(.segmented)
        .disabled(!model.hasControls)
    }
}

/// On/off private register.
struct PrivateToggle: View {
    @Environment(AppModel.self) private var model
    let setting: PrivateSetting
    var title: String?

    var body: some View {
        Toggle(title ?? setting.title, isOn: Binding(
            get: { model.value(setting) != 0 },
            set: { model.set(setting, $0 ? 1 : 0) }
        ))
        .toggleStyle(.switch)
        .disabled(!model.hasControls)
    }
}

/// Labels for numeric mode registers. Values whose meaning has not been
/// verified on the camera are shown as numbers.
enum ModeLabels {
    static func label(_ setting: PrivateSetting, _ value: Int) -> String {
        switch (setting, value) {
        // Verified against the scope's own menu.
        case (.colorMode, 0): "Color"
        case (.colorMode, 1): "B&W"
        case (.wbMode, 0): "Manual"
        case (.wbMode, 1): "Auto"
        case (.wbMode, 2): "ROI"
        case (.antiflicker, 0): "60 Hz"  // by elimination; matches ToupTek's SDK
        case (.antiflicker, 1): "50 Hz"
        case (.antiflicker, 2): "DC"
        default: "\(value)"
        }
    }
}
