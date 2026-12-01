import SwiftUI

@main
struct LoupeApp: App {
    @State private var model: AppModel
    @State private var mcp: MCPServer

    init() {
        let model = AppModel()
        _model = State(initialValue: model)
        _mcp = State(initialValue: MCPServer(model: model))
    }

    var body: some Scene {
        Window("Loupe", id: "main") {
            ContentView()
                .environment(model)
                .environment(mcp)
                .frame(minWidth: 760, minHeight: 420)
        }
        .windowToolbarStyle(.unified)
        .defaultSize(width: 1400, height: 860)
        .commands {
            SidebarCommands()
            CommandMenu("Capture") {
                Button("Snap Image", systemImage: "camera") { model.snap() }
                    .keyboardShortcut("t")
                Button(model.isRecording ? "Stop Recording" : "Start Recording",
                       systemImage: model.isRecording ? "stop.circle" : "record.circle") {
                    model.toggleRecording()
                }
                .keyboardShortcut("r")
                Divider()
                Button("Autofocus Once", systemImage: "scope") { model.autofocusOnce() }
                    .keyboardShortcut("f")
                Button("Focus In", systemImage: "plus.magnifyingglass") { model.nudgeFocus(by: 1) }
                    .keyboardShortcut("]")
                Button("Focus Out", systemImage: "minus.magnifyingglass") { model.nudgeFocus(by: -1) }
                    .keyboardShortcut("[")
                Divider()
                Button("Show Captures in Finder", systemImage: "folder") { model.revealCaptureFolder() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
            }
        }
    }
}
