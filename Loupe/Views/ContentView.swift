import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @State private var columns = NavigationSplitViewVisibility.detailOnly

    var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            SettingsSidebar()
                .navigationSplitViewColumnWidth(min: 280, ideal: 320, max: 420)
        } detail: {
            viewer
                .navigationTitle("Loupe")
                .toolbar(removing: .title)
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        }
        .task { await model.connect() }
    }

    /// Delivered frame size while streaming; nil leaves the window free.
    private var streamAspect: CGSize? {
        let stats = model.stats
        guard model.connection == .connected, stats.width > 0, stats.height > 0 else { return nil }
        return CGSize(width: Int(stats.width), height: Int(stats.height))
    }

    /// Live image edge to edge, under the glass sidebar and toolbar, with
    /// controls inside the safe area.
    private var viewer: some View {
        ZStack {
            ZStack {
                Color.black
                PreviewView(session: model.engine.session, aspect: streamAspect)
                    .opacity(model.connection == .connected ? 1 : 0)
                FlashView(trigger: model.flashID)
            }
            .backgroundExtensionEffect()
            .ignoresSafeArea()

            if model.connection == .connected {
                ViewerControls()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                    .padding(14)
            } else {
                StatusView()
            }

            ToastView()
                .frame(maxHeight: .infinity, alignment: .top)
                .padding(.top, 12)
        }
    }

}

/// Shown instead of video until the microscope is streaming.
private struct StatusView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            switch model.connection {
            case .searching:
                ProgressView("Looking for the microscope…")
                    .controlSize(.large)
            case .noCameraPermission:
                ContentUnavailableView {
                    Label("Camera Access Needed", systemImage: "video.slash")
                } description: {
                    Text("Allow Loupe to use the camera in System Settings → Privacy & Security → Camera.")
                } actions: {
                    Button("Open System Settings") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")!)
                    }
                    .buttonStyle(.glass)
                }
            case .notFound:
                ContentUnavailableView {
                    Label("No Microscope Connected", systemImage: "cable.connector.slash")
                } description: {
                    Text("Connect the ToupTek camera over USB. It will appear automatically.")
                } actions: {
                    Button("Try Again") { Task { await model.connect() } }
                        .buttonStyle(.glass)
                }
            case .failed(let message):
                ContentUnavailableView {
                    Label("Could Not Start the Camera", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(message)
                } actions: {
                    Button("Try Again") { Task { await model.connect() } }
                        .buttonStyle(.glass)
                }
            case .connected:
                EmptyView()
            }
        }
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }
}

/// Brief white flash when a snap is taken.
private struct FlashView: View {
    let trigger: Int
    @State private var opacity = 0.0

    var body: some View {
        Color.white
            .opacity(opacity)
            .allowsHitTesting(false)
            .onChange(of: trigger) {
                opacity = 0.55
                withAnimation(.easeOut(duration: 0.35)) { opacity = 0 }
            }
    }
}

/// Glass notification for saved captures and errors.
private struct ToastView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let toast = model.toast {
            HStack(spacing: 10) {
                Image(systemName: toast.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(toast.isError ? .yellow : .green)
                Text(toast.message)
                    .lineLimit(2)
                    .frame(maxWidth: 520, alignment: .leading)
                if let url = toast.url {
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .glassEffect(.regular, in: .capsule)
            .transition(.move(edge: .top).combined(with: .opacity))
            .task(id: toast.id) {
                try? await Task.sleep(for: .seconds(toast.isError ? 6 : 4))
                withAnimation { model.toast = nil }
            }
            .onTapGesture { withAnimation { model.toast = nil } }
        }
    }
}
