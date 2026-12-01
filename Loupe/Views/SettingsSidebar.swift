import SwiftUI

/// Adjustments sidebar, grouped like ToupTek's Windows software.
struct SettingsSidebar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            InspectorGroup("Capture & Resolution", systemImage: "camera.aperture", expanded: true) {
                Picker("Live", selection: Binding(
                    get: { model.activeMode },
                    set: { if let mode = $0 { model.select(mode: mode) } }
                )) {
                    ForEach(model.modes) { Text($0.label).tag(Optional($0)) }
                }
                .disabled(model.modes.isEmpty || model.isRecording)
                if model.connection == .connected, model.stats.width > 0 {
                    LabeledContent("Streaming") {
                        Text("\(model.stats.width) × \(model.stats.height) · \(Int(model.stats.fps.rounded())) fps")
                            .monospacedDigit()
                    }
                    .help("Size and frame rate the camera is delivering")
                }

                Picker("Snap Format", selection: $model.snapFormat) {
                    ForEach(SnapFormat.allCases) { Text($0.label).tag($0) }
                }
                Picker("Video Codec", selection: $model.videoCodec) {
                    ForEach(VideoCodec.allCases) { Text($0.label).tag($0) }
                }
                .disabled(model.isRecording)
                LabeledContent("Save To") {
                    HStack(spacing: 6) {
                        Button(model.captureFolder.lastPathComponent, systemImage: "folder") {
                            model.chooseCaptureFolder()
                        }
                        .help("Choose folder: \(model.captureFolder.path(percentEncoded: false))")
                        Button("Show in Finder", systemImage: "arrow.forward.circle.fill") {
                            model.revealCaptureFolder()
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help("Show captures in Finder (⇧⌘O)")
                    }
                }
            }

            InspectorGroup("Exposure & Gain", systemImage: "sun.max") {
                PrivateToggle(setting: .autoExposure)
                PrivateSlider(setting: .exposureTarget, title: "Target")
                DirectSlider(setting: .exposureTime, title: "Exposure")
                DirectSlider(setting: .gain)
                DefaultsButton {
                    model.resetPrivate([.autoExposure, .exposureTarget])
                    model.reset([.exposureTime, .gain])
                }
            }

            InspectorGroup("Focus", systemImage: "scope") {
                DirectSlider(setting: .focus, title: "Position")
                Button {
                    model.autofocusOnce()
                } label: {
                    Label(model.isAutofocusing ? "Focusing…" : "Autofocus Once", systemImage: "scope")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                .disabled(!model.hasControls || model.isAutofocusing)
                Button {
                    model.resetFocusToCMount()
                } label: {
                    Label("Reset to C-mount", systemImage: "arrow.uturn.backward")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                .disabled(!model.hasControls || model.isAutofocusing)
                .help("Return the sensor to the standard C-mount position (the scope's Conj. Cal.)")
            }

            InspectorGroup("White Balance", systemImage: "thermometer.sun") {
                PrivatePicker(setting: .wbMode)
                    .help("ROI balances once on the area last chosen in the scope's own menu")
                DirectSlider(setting: .wbRed, automatic: model.whiteBalanceIsAuto)
                DirectSlider(setting: .wbGreen, automatic: model.whiteBalanceIsAuto)
                DirectSlider(setting: .wbBlue, automatic: model.whiteBalanceIsAuto)
                DefaultsButton { model.reset([.wbRed, .wbGreen, .wbBlue]) }
                    .disabled(model.whiteBalanceIsAuto)
            }

            InspectorGroup("Color Adjustment", systemImage: "paintpalette") {
                PrivateSlider(setting: .brightness)
                PrivateSlider(setting: .contrast)
                PrivateSlider(setting: .saturation)
                PrivateSlider(setting: .gamma)
                PrivateSlider(setting: .sharpness)
                PrivateSlider(setting: .denoise)
                DefaultsButton {
                    model.resetPrivate([.brightness, .saturation, .gamma, .sharpness, .denoise])
                }
            }

            InspectorGroup("Power Frequency", systemImage: "bolt") {
                PrivatePicker(setting: .antiflicker, title: "Anti-flicker")
            }

            InspectorGroup("Color / Gray", systemImage: "circle.lefthalf.filled") {
                PrivatePicker(setting: .colorMode)
            }

            InspectorGroup("Flip", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right") {
                PrivateToggle(setting: .hflip)
                PrivateToggle(setting: .vflip)
            }

            InspectorGroup("Bitrate", systemImage: "gauge.with.dots.needle.67percent") {
                PrivateSlider(setting: .bitrate)
                DefaultsButton { model.resetPrivate([.bitrate]) }
            }

            InspectorGroup("Device", systemImage: "info.circle") {
                if let scope = model.microscope {
                    LabeledContent("Model", value: scope.name)
                    LabeledContent("USB Port", value: scope.portID)
                    LabeledContent("Firmware", value: scope.firmwareString)
                    if let serial = scope.serial { LabeledContent("Serial", value: serial) }
                } else {
                    Text("Not connected").foregroundStyle(.secondary)
                }
                if let error = model.controlsError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                }
                Button("Reload from Camera", systemImage: "arrow.clockwise") {
                    Task {
                        await model.refreshControls()
                        await model.readPrivateValues()
                    }
                }
                .disabled(model.microscope == nil)
            }

            AgentGroup()
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }
}

private struct DefaultsButton: View {
    @Environment(AppModel.self) private var model
    let action: () -> Void

    var body: some View {
        HStack {
            Spacer()
            Button("Defaults", action: action)
                .controlSize(.small)
                .disabled(!model.hasControls)
        }
    }
}

/// The MCP server switch, with what an agent client needs to connect.
private struct AgentGroup: View {
    @Environment(MCPServer.self) private var mcp

    var body: some View {
        @Bindable var mcp = mcp
        InspectorGroup("Agents", systemImage: "sparkles") {
            Toggle("MCP Server", isOn: $mcp.isEnabled)
                .toggleStyle(.switch)
            if mcp.isEnabled {
                LabeledContent("Status") {
                    Label(statusText, systemImage: statusIcon)
                        .foregroundStyle(mcp.status == .listening ? Color.secondary : Color.orange)
                }
                LabeledContent("URL") {
                    Text(mcp.endpoint)
                        .textSelection(.enabled)
                        .monospaced()
                        .font(.caption)
                }
                if let last = mcp.lastRequest {
                    LabeledContent("Last Request") {
                        Text(last, format: .relative(presentation: .named))
                    }
                }
                HStack {
                    Spacer()
                    Button("Copy Claude Code Command", systemImage: "doc.on.doc") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(mcp.addCommand, forType: .string)
                    }
                    .controlSize(.small)
                }
            }
            Text("Lets AI agents on this Mac see through the microscope and change its settings. Only programs on this Mac can connect.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var statusText: String {
        switch mcp.status {
        case .off: "Off"
        case .starting: "Starting"
        case .listening: mcp.clientName.map { "Listening · \($0)" } ?? "Listening"
        case .failed(let message): message
        }
    }

    private var statusIcon: String {
        switch mcp.status {
        case .listening: "dot.radiowaves.left.and.right"
        case .failed: "exclamationmark.triangle"
        default: "circle.dotted"
        }
    }
}
