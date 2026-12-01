import SwiftUI

/// Compact glass controls along the viewer's trailing edge, like Maps:
/// focus at the top, capture at the bottom.
struct ViewerControls: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        GlassEffectContainer(spacing: 10) {
            VStack(alignment: .trailing, spacing: 10) {
                if model.hasControls {
                    FocusControls()
                }
                Spacer(minLength: 20)
                CaptureControls()
            }
        }
    }
}

/// One Maps-style round glass button.
struct EdgeButton<Label: View>: View {
    let help: String
    let action: () -> Void
    @ViewBuilder let label: Label

    var body: some View {
        Button(action: action) {
            label
                .font(.system(size: 15, weight: .medium))
                .frame(width: EdgeMetrics.size, height: EdgeMetrics.size)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .help(help)
    }
}

enum EdgeMetrics {
    static let size: CGFloat = 36
}

private struct FocusControls: View {
    @Environment(AppModel.self) private var model
    @State private var showSlider = false

    var body: some View {
        VStack(spacing: 10) {
            EdgeButton(help: "Autofocus once (⌘F)", action: model.autofocusOnce) {
                if model.isAutofocusing {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "scope")
                }
            }

            EdgeButton(help: "Focus position", action: { showSlider.toggle() }) {
                Image(systemName: "slider.horizontal.below.rectangle")
            }
            .popover(isPresented: $showSlider, arrowEdge: .leading) {
                FocusPopover()
            }
        }
    }

}

private struct FocusPopover: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let focus = model.controls[.focus] {
                HStack {
                    Text("Focus").font(.headline)
                    Spacer()
                    Text(focus.value, format: .number)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 8) {
                    Button { model.nudgeFocus(by: -1) } label: { Image(systemName: "minus") }
                        .buttonRepeatBehavior(.enabled)
                    IntSlider(value: focus.value, range: focus.min...focus.max) { model.set(.focus, $0) }
                    Button { model.nudgeFocus(by: 1) } label: { Image(systemName: "plus") }
                        .buttonRepeatBehavior(.enabled)
                }
                .buttonStyle(.borderless)
                .disabled(!focus.writable)
                Button {
                    model.autofocusOnce()
                } label: {
                    Label(model.isAutofocusing ? "Focusing…" : "Autofocus Once", systemImage: "scope")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                .disabled(model.isAutofocusing)
            }
        }
        .padding(16)
        .frame(width: 280)
    }
}

private struct CaptureControls: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .trailing, spacing: 10) {
            EdgeButton(help: "Snap image (⌘T)", action: model.snap) {
                Image(systemName: "camera")
            }

            HStack(spacing: 8) {
                if let started = model.recordingStarted {
                    Text(timerInterval: started...Date.distantFuture, countsDown: false)
                        .font(.callout.weight(.semibold))
                        .monospacedDigit()
                        .padding(.horizontal, 12)
                        .frame(height: EdgeMetrics.size)
                        .glassEffect(.regular.tint(.red), in: .capsule)
                        .transition(.opacity.combined(with: .scale(scale: 0.8, anchor: .trailing)))
                }
                EdgeButton(help: model.isRecording ? "Stop recording (⌘R)" : "Record video (⌘R)",
                           action: model.toggleRecording) {
                    Image(systemName: model.isRecording ? "stop.fill" : "record.circle")
                        .foregroundStyle(.red)
                }
            }
            .animation(.snappy, value: model.isRecording)
        }
    }
}
