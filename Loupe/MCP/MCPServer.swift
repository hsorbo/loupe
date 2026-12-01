import CoreGraphics
import Foundation
import Observation

/// Model Context Protocol server: lets AI agents on this Mac see through the
/// microscope and adjust it, through the same model the window shows.
/// Streamable HTTP at `http://127.0.0.1:<port>/mcp`, loopback only, off by default.
@Observable
final class MCPServer {
    enum Status: Equatable {
        case off
        case starting
        case listening
        case failed(String)
    }

    private(set) var status: Status = .off
    private(set) var lastRequest: Date?
    private(set) var clientName: String?

    var isEnabled: Bool {
        get { access(keyPath: \.isEnabled); return defaults.bool(forKey: "mcp.enabled") }
        set {
            withMutation(keyPath: \.isEnabled) { defaults.set(newValue, forKey: "mcp.enabled") }
            newValue ? start() : stop()
        }
    }

    /// `defaults write com.github.hsorbo.loupe mcp.port <port>` overrides it.
    let port: UInt16
    var endpoint: String { "http://127.0.0.1:\(port)/mcp" }
    var addCommand: String { "claude mcp add --transport http loupe \(endpoint)" }

    private let model: AppModel
    private let defaults = UserDefaults.standard
    private var http: LocalHTTPServer?

    init(model: AppModel) {
        self.model = model
        let saved = defaults.integer(forKey: "mcp.port")
        port = (1024...65535).contains(saved) ? UInt16(saved) : 7710
        if isEnabled { start() }
    }

    private func start() {
        guard http == nil else { return }
        let server = LocalHTTPServer(port: port) { [weak self] request in
            await self?.respond(to: request) ?? .text(503, "Loupe is shutting down")
        } onState: { [weak self] state in
            Task { @MainActor in self?.update(state) }
        }
        http = server
        server.start()
    }

    private func stop() {
        http?.stop()
        http = nil
        status = .off
    }

    private func update(_ state: LocalHTTPServer.State) {
        guard http != nil else { return }
        switch state {
        case .starting: status = .starting
        case .listening: status = .listening
        case .failed(let message): status = .failed(message)
        case .stopped: status = .off
        }
    }

    // MARK: HTTP

    private func respond(to request: HTTPRequest) async -> HTTPResponse {
        guard request.path == "/mcp" else { return .text(404, "Not found. The MCP endpoint is /mcp.") }
        guard request.method == "POST" else {
            // No server-initiated stream: every response is a plain JSON body.
            return .text(405, "Use POST", headers: [("Allow", "POST")])
        }
        guard request.headers["content-type"]?.lowercased().hasPrefix("application/json") == true else {
            return .text(415, "Content-Type must be application/json")
        }
        guard let message = try? JSONDecoder().decode(JSONValue.self, from: request.body) else {
            return .json(Self.error(id: .null, code: -32700, message: "Parse error").encoded(), status: 400)
        }
        lastRequest = .now
        if let batch = message.array {
            var replies: [JSONValue] = []
            for item in batch {
                if let reply = await handle(item) { replies.append(reply) }
            }
            return replies.isEmpty ? HTTPResponse(status: 202) : .json(JSONValue.array(replies).encoded())
        }
        guard let reply = await handle(message) else { return HTTPResponse(status: 202) }
        return .json(reply.encoded())
    }

    // MARK: JSON-RPC

    private struct RPCError: Error {
        let code: Int
        let message: String
    }

    private static let protocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    private static func error(id: JSONValue, code: Int, message: String) -> JSONValue {
        ["jsonrpc": "2.0", "id": id, "error": ["code": .int(code), "message": .string(message)]]
    }

    /// A reply for requests; nil for notifications and responses.
    private func handle(_ message: JSONValue) async -> JSONValue? {
        guard let method = message["method"]?.string else { return nil }
        guard let id = message["id"] else { return nil }
        let params = message["params"] ?? [:]
        do {
            let result = try await dispatch(method, params)
            return ["jsonrpc": "2.0", "id": id, "result": result]
        } catch let error as RPCError {
            return Self.error(id: id, code: error.code, message: error.message)
        } catch {
            return Self.error(id: id, code: -32603, message: error.localizedDescription)
        }
    }

    private func dispatch(_ method: String, _ params: JSONValue) async throws -> JSONValue {
        switch method {
        case "initialize":
            clientName = params["clientInfo"]?["name"]?.string
            let requested = params["protocolVersion"]?.string ?? ""
            let version = Self.protocolVersions.contains(requested) ? requested : Self.protocolVersions[0]
            let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            return [
                "protocolVersion": .string(version),
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "loupe", "title": "Loupe", "version": JSONValue(appVersion ?? "0")],
                "instructions": .string(Self.instructions),
            ]
        case "ping":
            return [:]
        case "tools/list":
            return ["tools": .array(Tool.allCases.map(\.definition))]
        case "tools/call":
            guard let name = params["name"]?.string else { throw RPCError(code: -32602, message: "Missing tool name") }
            guard let tool = Tool(rawValue: name) else { throw RPCError(code: -32602, message: "Unknown tool: \(name)") }
            do {
                let content = try await run(tool, params["arguments"]?.object ?? [:])
                return ["content": .array(content), "isError": false]
            } catch {
                return ["content": [Self.text(error.localizedDescription)], "isError": true]
            }
        default:
            throw RPCError(code: -32601, message: "Method not found: \(method)")
        }
    }

    private static let instructions = """
        Loupe is the macOS viewer for a ToupTek X5FCAM4K8MPA USB microscope camera. These tools act on \
        the camera Loupe is showing; the person at the Mac sees every change in Loupe's window. \
        Start with get_status, then get_controls. capture_image returns the live camera frame (not a \
        screenshot), so you can look at the sample. Settings use raw firmware units. Changing focus, \
        white balance or exposure changes what the person sees, so make the changes the task needs.
        """

    // MARK: Tools

    enum Tool: String, CaseIterable {
        case getStatus = "get_status"
        case getControls = "get_controls"
        case setControls = "set_controls"
        case resetControls = "reset_controls"
        case captureImage = "capture_image"
        case autofocusOnce = "autofocus_once"
        case resetFocus = "reset_focus"
        case setResolution = "set_resolution"
        case startRecording = "start_recording"
        case stopRecording = "stop_recording"

        /// Settings agents may write. `af_mode` triggers actions instead: see the focus tools.
        static let settableNames: [JSONValue] =
            DirectSetting.allCases.map { .string($0.rawValue) }
            + PrivateSetting.allCases.filter { $0 != .afMode }.map { .string($0.rawValue) }

        static let resettableNames: [JSONValue] =
            DirectSetting.allCases.map { .string($0.rawValue) }
            + PrivateSetting.allCases.filter { $0.recordedDefault != nil }.map { .string($0.rawValue) }

        var definition: JSONValue {
            [
                "name": .string(rawValue),
                "title": .string(title),
                "description": .string(summary),
                "inputSchema": inputSchema,
                "annotations": [
                    "readOnlyHint": .bool(self == .getStatus || self == .getControls),
                    "destructiveHint": false,
                    "idempotentHint": .bool(self != .startRecording && self != .captureImage),
                    "openWorldHint": false,
                ],
            ]
        }

        private var title: String {
            switch self {
            case .getStatus: "Get Status"
            case .getControls: "Get Controls"
            case .setControls: "Set Controls"
            case .resetControls: "Reset Controls"
            case .captureImage: "Capture Image"
            case .autofocusOnce: "Autofocus Once"
            case .resetFocus: "Reset Focus to C-mount"
            case .setResolution: "Set Resolution"
            case .startRecording: "Start Recording"
            case .stopRecording: "Stop Recording"
            }
        }

        private var summary: String {
            switch self {
            case .getStatus:
                "Connection, microscope identity, live resolution and frame rate, available resolutions, recording state and capture settings. Read-only."
            case .getControls:
                "Read every setting from the camera: direct controls (focus, exposure_time, gain, wb_red, wb_green, wb_blue) with ranges, steps and camera defaults, and private settings (flips, exposure target, auto exposure, color adjustment, white balance mode, anti-flicker, color mode, bitrate) with their accepted ranges and value labels. Raw firmware units. Read-only."
            case .setControls:
                "Change settings, applied in the given order and each confirmed by reading it back. The whole batch is checked against ranges and steps before the first write. focus moves the sensor (raw 0-854, about 18.7 µm per unit; 288 is the standard C-mount position). exposure_time and gain only take effect with auto_exposure 0. wb_mode: 0 manual, 1 auto (wb_red and wb_blue keep adjusting), 2 ROI (balances once on the area chosen in the scope's own menu). color_mode: 0 color, 1 black and white. antiflicker: 0 AC 60 Hz, 1 AC 50 Hz, 2 DC. hflip, vflip, auto_exposure: 0 or 1. Use get_controls for the other ranges."
            case .resetControls:
                "Reset settings to defaults: direct controls to the camera's own defaults (resetting focus moves the sensor), private settings to the values of ToupTek's software's Defaults buttons."
            case .captureImage:
                "Capture the next live frame from the microscope camera and return it as a JPEG image, so you can see the sample. The frame is decoded by macOS and re-encoded; it is not a screen capture. With save true, the full-resolution frame is also written to Loupe's capture folder in its snap format, and the path is returned."
            case .autofocusOnce:
                "Run the camera's One Push autofocus: a contrast scan of about 3 s that leaves the sensor at the sharpest position. Waits until focus settles and returns the focus position before and after."
            case .resetFocus:
                "Move the sensor back to the standard C-mount position (conjugate calibration, focus 288). Waits until focus settles."
            case .setResolution:
                "Change the live stream resolution, which is also the capture resolution. Not while recording. get_status lists the available resolutions."
            case .startRecording:
                "Start recording video to Loupe's capture folder; returns once frames are being written. With duration_seconds, records that long, stops and returns the finished file; otherwise call stop_recording."
            case .stopRecording:
                "Stop recording and wait for the movie file to be written. Returns its path."
            }
        }

        private var inputSchema: JSONValue {
            switch self {
            case .getStatus, .getControls, .autofocusOnce, .resetFocus, .stopRecording:
                ["type": "object", "properties": [:], "additionalProperties": false]
            case .setControls:
                [
                    "type": "object",
                    "properties": [
                        "changes": [
                            "type": "array",
                            "minItems": 1,
                            "items": [
                                "type": "object",
                                "properties": [
                                    "setting": ["type": "string", "enum": .array(Self.settableNames)],
                                    "value": ["type": "integer"],
                                ],
                                "required": ["setting", "value"],
                                "additionalProperties": false,
                            ],
                        ],
                    ],
                    "required": ["changes"],
                    "additionalProperties": false,
                ]
            case .resetControls:
                [
                    "type": "object",
                    "properties": [
                        "settings": [
                            "type": "array",
                            "minItems": 1,
                            "items": ["type": "string", "enum": .array(Self.resettableNames)],
                        ],
                    ],
                    "required": ["settings"],
                    "additionalProperties": false,
                ]
            case .captureImage:
                [
                    "type": "object",
                    "properties": [
                        "max_dimension": [
                            "type": "integer", "minimum": 0, "maximum": 8192, "default": 1568,
                            "description": "Scale the returned image down so neither side exceeds this many pixels; 0 returns the full resolution.",
                        ],
                        "save": [
                            "type": "boolean", "default": false,
                            "description": "Also save the full-resolution frame to Loupe's capture folder.",
                        ],
                    ],
                    "additionalProperties": false,
                ]
            case .setResolution:
                [
                    "type": "object",
                    "properties": [
                        "resolution": ["type": "string", "description": "Width x height, such as 3840x2160."],
                    ],
                    "required": ["resolution"],
                    "additionalProperties": false,
                ]
            case .startRecording:
                [
                    "type": "object",
                    "properties": [
                        "duration_seconds": [
                            "type": "number", "minimum": 1, "maximum": 300,
                            "description": "Record this long, then stop and return the file.",
                        ],
                    ],
                    "additionalProperties": false,
                ]
            }
        }
    }

    private func run(_ tool: Tool, _ args: [String: JSONValue]) async throws -> [JSONValue] {
        switch tool {
        case .getStatus:
            return [Self.text(status(of: model))]

        case .getControls:
            try await model.reloadFromCamera()
            return [Self.text(controls(of: model))]

        case .setControls:
            let changes = try parseChanges(args["changes"])
            var applied: [JSONValue] = []
            for change in changes {
                do {
                    applied.append(try await apply(change))
                } catch {
                    let done = applied.isEmpty ? "" : " Applied before the failure: \(JSONValue.array(applied).text)"
                    throw DeviceError("\(change.name): \(error.localizedDescription)\(done)")
                }
            }
            announce("Agent set " + changes.map { "\($0.name) \($0.value)" }.joined(separator: ", "))
            return [Self.text(["applied": .array(applied)])]

        case .resetControls:
            guard let names = args["settings"]?.array?.compactMap(\.string), !names.isEmpty else {
                throw DeviceError("settings must list at least one setting")
            }
            var direct: [DirectSetting] = []
            var changes: [(PrivateSetting, Int)] = []
            for name in names {
                if let setting = DirectSetting(rawValue: name) {
                    direct.append(setting)
                } else if let setting = PrivateSetting(rawValue: name), let value = setting.recordedDefault {
                    changes.append((setting, value))
                } else {
                    throw DeviceError("\(name) has no known default")
                }
            }
            var values: [String: JSONValue] = [:]
            for state in try await model.resetNow(direct) { values[state.setting.rawValue] = .int(state.value) }
            if !changes.isEmpty {
                let readBack = try await model.write(changes)
                for (setting, value) in changes { values[setting.rawValue] = .int(readBack[setting] ?? value) }
            }
            announce("Agent reset " + names.joined(separator: ", "))
            return [Self.text(["values": .object(values)])]

        case .captureImage:
            let maxDimension = args["max_dimension"]?.int ?? 1568
            guard (0...8192).contains(maxDimension) else { throw DeviceError("max_dimension must be 0 to 8192") }
            let image = try await model.grabFrame()
            let jpeg = try await CaptureEngine.jpeg(image, maxDimension: maxDimension)
            var info: [String: JSONValue] = [
                "frame": ["width": .int(image.width), "height": .int(image.height)],
                "returned": ["width": .int(jpeg.width), "height": .int(jpeg.height), "format": "jpeg"],
                "captured_at": .string(Date.now.ISO8601Format()),
                "processing": "AVFoundation-decoded camera frame, re-encoded as JPEG",
                "focus": JSONValue(model.controls[.focus]?.value),
            ]
            if args["save"]?.bool == true {
                let url = try await model.save(image)
                info["saved_path"] = .string(url.path(percentEncoded: false))
                announce("Agent saved \(url.lastPathComponent)", url: url)
            }
            return [
                Self.text(.object(info)),
                ["type": "image", "data": .string(jpeg.data.base64EncodedString()), "mimeType": "image/jpeg"],
            ]

        case .autofocusOnce:
            let before = model.controls[.focus]?.value
            announce("Agent started autofocus")
            let after = try await model.runAutofocus()
            return [Self.text(["focus_before": JSONValue(before), "focus_after": .int(after)])]

        case .resetFocus:
            let before = model.controls[.focus]?.value
            announce("Agent reset focus to C-mount")
            let after = try await model.runFocusReset()
            return [Self.text(["focus_before": JSONValue(before), "focus_after": .int(after)])]

        case .setResolution:
            guard let id = args["resolution"]?.string?.lowercased().replacingOccurrences(of: " ", with: "") else {
                throw DeviceError("resolution is required, such as 3840x2160")
            }
            guard let mode = model.modes.first(where: { $0.id == id }) else {
                throw DeviceError("\(id) is not available. Available: \(model.modes.map(\.id).joined(separator: ", "))")
            }
            try await model.switchMode(to: mode)
            announce("Agent switched to \(mode.label)")
            return [Self.text(["resolution": .string(mode.id), "max_fps": .double(mode.maxFrameRate.rounded())])]

        case .startRecording:
            let duration = args["duration_seconds"].flatMap { value -> Double? in
                if case .double(let seconds) = value { return seconds }
                return value.int.map(Double.init)
            }
            if let duration, !(1...300).contains(duration) { throw DeviceError("duration_seconds must be 1 to 300") }
            let url = try await model.startRecording()
            announce("Agent started recording")
            guard let duration else {
                return [Self.text(["recording": true, "path": .string(url.path(percentEncoded: false))])]
            }
            try await Task.sleep(for: .seconds(duration))
            let finished = try await model.stopRecording()
            return [Self.text(["recording": false, "path": .string(finished.path(percentEncoded: false)),
                               "seconds": .double(duration)])]

        case .stopRecording:
            let started = model.recordingStarted
            let url = try await model.stopRecording()
            var result: [String: JSONValue] = ["recording": false, "path": .string(url.path(percentEncoded: false))]
            if let started { result["seconds"] = .double((Date.now.timeIntervalSince(started) * 10).rounded() / 10) }
            return [Self.text(.object(result))]
        }
    }

    // MARK: Settings

    private enum AnySetting {
        case direct(DirectSetting)
        case privateSetting(PrivateSetting)
    }

    private struct Change {
        let setting: AnySetting
        let name: String
        let value: Int
    }

    /// Check a whole batch before anything is written.
    private func parseChanges(_ value: JSONValue?) throws -> [Change] {
        guard let items = value?.array, !items.isEmpty else { throw DeviceError("changes must list at least one change") }
        var seen: Set<String> = []
        return try items.map { item in
            guard let name = item["setting"]?.string else { throw DeviceError("Each change needs a setting") }
            guard let value = item["value"]?.int else { throw DeviceError("\(name) needs an integer value") }
            guard seen.insert(name).inserted else { throw DeviceError("\(name) appears more than once") }
            if let setting = DirectSetting(rawValue: name) {
                guard let state = model.controls[setting] else { throw DeviceError("\(name) is not available") }
                guard state.writable else { throw DeviceError("\(name) is read-only") }
                guard (state.min...state.max).contains(value) else {
                    throw DeviceError("\(name)=\(value) is outside \(state.min)...\(state.max)")
                }
                guard (value - state.min) % max(state.step, 1) == 0 else {
                    throw DeviceError("\(name)=\(value) is not a multiple of its step \(state.step)")
                }
                return Change(setting: .direct(setting), name: name, value: value)
            }
            if let setting = PrivateSetting(rawValue: name), setting != .afMode {
                guard setting.range.contains(value) else {
                    throw DeviceError("\(name)=\(value) is outside \(setting.range.lowerBound)...\(setting.range.upperBound)")
                }
                return Change(setting: .privateSetting(setting), name: name, value: value)
            }
            throw DeviceError("Unknown setting \(name)")
        }
    }

    private func apply(_ change: Change) async throws -> JSONValue {
        switch change.setting {
        case .direct(let setting):
            let state = try await model.write(setting, change.value)
            return ["setting": .string(change.name), "value": .int(state.value), "verified": true]
        case .privateSetting(let setting):
            let readBack = try await model.write([(setting, change.value)])
            guard let value = readBack[setting] else {
                return ["setting": .string(change.name), "value": .int(change.value), "verified": false]
            }
            guard value == change.value else {
                throw DeviceError("requested \(change.value), the camera reports \(value)")
            }
            return ["setting": .string(change.name), "value": .int(value), "verified": true]
        }
    }

    // MARK: Reports

    private func status(of model: AppModel) -> JSONValue {
        let connection: JSONValue = switch model.connection {
        case .searching: "searching"
        case .noCameraPermission: "no_camera_permission"
        case .notFound: "not_found"
        case .connected: "connected"
        case .failed(let message): .string("failed: \(message)")
        }
        let microscope: JSONValue = model.microscope.map { scope in
            [
                "model": .string(scope.name),
                "usb_port": .string(scope.portID),
                "firmware": .string(scope.firmwareString),
                "serial": JSONValue(scope.serial),
                "controls_supported": .bool(scope.knownControlProfile),
            ]
        } ?? .null
        var recording: [String: JSONValue] = ["active": .bool(model.isRecording)]
        if let url = model.recordingURL { recording["path"] = .string(url.path(percentEncoded: false)) }
        if let started = model.recordingStarted {
            recording["seconds"] = .double((Date.now.timeIntervalSince(started) * 10).rounded() / 10)
        }
        return [
            "connection": connection,
            "microscope": microscope,
            "stream": [
                "width": .int(Int(model.stats.width)),
                "height": .int(Int(model.stats.height)),
                "fps": .double((model.stats.fps * 10).rounded() / 10),
            ],
            "resolution": JSONValue(model.activeMode?.id),
            "resolutions": .array(model.modes.map {
                ["id": .string($0.id), "width": .int(Int($0.width)), "height": .int(Int($0.height)),
                 "max_fps": .double($0.maxFrameRate.rounded())]
            }),
            "recording": .object(recording),
            "focus_moving": .bool(model.isAutofocusing),
            "capture_folder": .string(model.captureFolder.path(percentEncoded: false)),
            "snap_format": .string(model.snapFormat.rawValue),
            "video_codec": .string(model.videoCodec.rawValue),
        ]
    }

    private func controls(of model: AppModel) -> JSONValue {
        var direct: [String: JSONValue] = [:]
        for setting in DirectSetting.allCases {
            guard let state = model.controls[setting] else { continue }
            direct[setting.rawValue] = [
                "value": .int(state.value), "min": .int(state.min), "max": .int(state.max),
                "step": .int(state.step), "default": .int(state.default), "writable": .bool(state.writable),
            ]
        }
        var privateSettings: [String: JSONValue] = [:]
        for setting in PrivateSetting.readable {
            var entry: [String: JSONValue] = [
                "value": JSONValue(model.privateValues[setting]),
                "min": .int(setting.range.lowerBound),
                "max": .int(setting.range.upperBound),
            ]
            if let value = setting.recordedDefault { entry["default"] = .int(value) }
            let labels = setting.range.reduce(into: [String: JSONValue]()) { labels, value in
                let label = ModeLabels.label(setting, value)
                if label != "\(value)" { labels["\(value)"] = .string(label) }
            }
            if !labels.isEmpty { entry["labels"] = .object(labels) }
            privateSettings[setting.rawValue] = .object(entry)
        }
        return [
            "direct": .object(direct),
            "private": .object(privateSettings),
            "notes": [
                "Values are raw firmware units.",
                "focus: about 18.7 µm per unit (inferred); 288 is the standard C-mount position.",
                "With auto_exposure 1 the camera sets exposure_time and gain itself.",
                "With wb_mode 1 the camera keeps adjusting wb_red and wb_blue; wb_green stays at 512.",
                "Private ranges are recorded envelopes, not validated firmware limits.",
            ],
        ]
    }

    // MARK: Helpers

    private static func text(_ value: JSONValue) -> JSONValue {
        ["type": "text", "text": .string(value.text)]
    }

    private static func text(_ message: String) -> JSONValue {
        ["type": "text", "text": .string(message)]
    }

    /// Show agent activity in the viewer, so changes never happen unseen.
    private func announce(_ message: String, url: URL? = nil) {
        model.toast = AppModel.Toast(message: message, url: url)
    }
}
