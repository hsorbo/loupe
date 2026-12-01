import AVFoundation
import AppKit
import Observation

/// Application state: the connected microscope, its controls, and capture.
@Observable
final class AppModel {
    enum Connection: Equatable {
        case searching
        case noCameraPermission
        case notFound
        case connected
        case failed(String)
    }

    struct Toast: Identifiable, Equatable {
        let id = UUID()
        let message: String
        var url: URL?
        var isError = false
    }

    // MARK: Published state

    private(set) var connection: Connection = .searching
    private(set) var microscope: MicroscopeInfo?
    private(set) var controls: [DirectSetting: ControlState] = [:]
    private(set) var controlsError: String?
    /// Last values written from this Mac; the camera cannot report them.
    private(set) var privateValues: [PrivateSetting: Int] = [:]
    private(set) var modes: [VideoMode] = []
    private(set) var activeMode: VideoMode?
    private(set) var stats = StreamStats()
    private(set) var recordingStarted: Date?
    private(set) var isAutofocusing = false
    private(set) var flashID = 0
    var toast: Toast?

    var isRecording: Bool { recordingStarted != nil }
    var hasControls: Bool { microscope?.knownControlProfile == true && !controls.isEmpty }

    // MARK: Preferences

    var snapFormat: SnapFormat {
        get { access(keyPath: \.snapFormat); return SnapFormat(rawValue: defaults.string(forKey: "snapFormat") ?? "") ?? .png }
        set { withMutation(keyPath: \.snapFormat) { defaults.set(newValue.rawValue, forKey: "snapFormat") } }
    }
    var videoCodec: VideoCodec {
        get { access(keyPath: \.videoCodec); return VideoCodec(rawValue: defaults.string(forKey: "videoCodec") ?? "") ?? .hevc }
        set { withMutation(keyPath: \.videoCodec) { defaults.set(newValue.rawValue, forKey: "videoCodec") } }
    }
    var captureFolder: URL {
        get {
            access(keyPath: \.captureFolder)
            if let path = defaults.string(forKey: "captureFolder") { return URL(filePath: path, directoryHint: .isDirectory) }
            return URL.picturesDirectory.appending(path: "Loupe", directoryHint: .isDirectory)
        }
        set { withMutation(keyPath: \.captureFolder) { defaults.set(newValue.path(percentEncoded: false), forKey: "captureFolder") } }
    }

    // MARK: Internals

    let engine = CaptureEngine()
    private let usb = MicroscopeController()
    private let defaults = UserDefaults.standard
    private var pendingWrites: [WriteKey: Int] = [:]
    private var writesInFlight: Set<WriteKey> = []
    private var observers: [NSObjectProtocol] = []

    private enum WriteKey: Hashable {
        case direct(DirectSetting)
        case privateSetting(PrivateSetting)
    }

    init() {
        engine.onStats = { [weak self] in self?.stats = $0 }
        engine.onRecordingFinished = { [weak self] url, error in self?.recordingFinished(url: url, error: error) }
        let center = NotificationCenter.default
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let uniqueID = (note.object as? AVCaptureDevice)?.uniqueID
                MainActor.assumeIsolated { self?.deviceListChanged(uniqueID: uniqueID) }
            })
        }
    }

    // MARK: Connection

    func connect() async {
        connection = .searching
        guard await CaptureEngine.requestAccess() else {
            connection = .noCameraPermission
            return
        }
        do {
            let found = await usb.list()
            guard let scope = found.first(where: \.knownControlProfile) ?? found.first,
                  let device = CaptureEngine.device(uniqueID: scope.captureUniqueID)
            else {
                microscope = nil
                connection = .notFound
                return
            }
            microscope = scope
            loadPrivateValues()
            modes = CaptureEngine.modes(of: device)
            let saved = defaults.string(forKey: "videoMode")
            let mode = modes.first { $0.id == saved } ?? modes.first
            try await engine.start(uniqueID: scope.captureUniqueID, mode: mode)
            activeMode = mode
            connection = .connected
            await refreshControls()
            await readPrivateValues()
        } catch {
            connection = .failed(error.localizedDescription)
        }
    }

    /// Reconnect when a camera appears while we have none, or when ours goes away.
    private func deviceListChanged(uniqueID: String?) {
        let ours = microscope?.captureUniqueID
        guard connection != .connected || uniqueID == nil || uniqueID == ours else { return }
        if isRecording { engine.stopRecording() }
        Task { await connect() }
    }

    func select(mode: VideoMode) {
        guard let uniqueID = microscope?.captureUniqueID, mode != activeMode, !isRecording else { return }
        defaults.set(mode.id, forKey: "videoMode")
        Task {
            do {
                try await engine.start(uniqueID: uniqueID, mode: mode)
                activeMode = mode
            } catch {
                show(error)
            }
        }
    }

    // MARK: Direct controls

    func refreshControls() async {
        guard let camera = microscope, camera.knownControlProfile else {
            controls = [:]
            controlsError = microscope.map { "Unverified firmware \($0.firmwareString): controls are disabled" }
            return
        }
        do {
            let states = try await usb.controls(camera)
            controls = Dictionary(uniqueKeysWithValues: states.map { ($0.setting, $0) })
            controlsError = nil
        } catch {
            controlsError = error.localizedDescription
        }
    }

    func set(_ setting: DirectSetting, _ value: Int) {
        guard var state = controls[setting], state.writable else { return }
        let snapped = state.min + ((value - state.min) / max(state.step, 1)) * max(state.step, 1)
        let clamped = min(max(snapped, state.min), state.max)
        guard clamped != state.value else { return }
        state.value = clamped
        controls[setting] = state
        enqueue(.direct(setting), clamped)
    }

    func nudgeFocus(by steps: Int) {
        guard let state = controls[.focus] else { return }
        set(.focus, state.value + steps * max(state.step, 1))
    }

    func reset(_ settings: [DirectSetting]) {
        guard let camera = microscope else { return }
        let writable = settings.filter { controls[$0]?.writable == true }
        guard !writable.isEmpty else { return }
        Task {
            do {
                for setting in writable { controls[setting] = try await usb.reset(setting, on: camera) }
            } catch {
                show(error)
                await refreshControls()
            }
        }
    }

    // MARK: Private controls

    func value(_ setting: PrivateSetting) -> Int {
        privateValues[setting] ?? setting.recordedDefault ?? setting.range.lowerBound
    }

    func set(_ setting: PrivateSetting, _ value: Int) {
        let clamped = min(max(value, setting.range.lowerBound), setting.range.upperBound)
        guard privateValues[setting] != clamped else { return }
        privateValues[setting] = clamped
        savePrivateValues()
        enqueue(.privateSetting(setting), clamped)
    }

    /// Settings in `settings` that have a recorded ToupLite default.
    func resettable(_ settings: [PrivateSetting]) -> [PrivateSetting] {
        settings.filter { $0.recordedDefault != nil }
    }

    func resetPrivate(_ settings: [PrivateSetting]) {
        guard let camera = microscope else { return }
        let changes = settings.compactMap { setting in setting.recordedDefault.map { (setting, $0) } }
        guard !changes.isEmpty else { return }
        Task {
            do {
                try await usb.set(changes, on: camera)
                for (setting, value) in changes { privateValues[setting] = value }
                savePrivateValues()
                if settings.contains(.autoExposure) { await refreshControls() }
            } catch {
                show(error)
            }
        }
    }

    func autofocusOnce() {
        runFocusCommand { try await self.usb.autofocusOnce($0) }
    }

    func resetFocusToCMount() {
        runFocusCommand { try await self.usb.resetFocusToCMount($0) }
    }

    /// Send a camera-driven focus command, then follow the sensor until it
    /// settles so the slider moves with it.
    private func runFocusCommand(_ command: @escaping (MicroscopeInfo) async throws -> Void) {
        guard let camera = microscope, !isAutofocusing else { return }
        isAutofocusing = true
        Task {
            defer { isAutofocusing = false }
            do {
                try await command(camera)
                await followFocus(on: camera)
            } catch {
                show(error)
            }
        }
    }

    /// One Push AF pauses up to about 0.8 s between scan passes, so the
    /// position must hold for longer than that before it counts as settled.
    private func followFocus(on camera: MicroscopeInfo) async {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(10)
        var last = controls[.focus]?.value
        var settledSince = clock.now
        while clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(120))
            guard let value = try? await usb.value(.focus, on: camera) else { break }
            if value != last {
                last = value
                settledSince = clock.now
                controls[.focus]?.value = value
            } else if clock.now - settledSince > .seconds(1.5) {
                break
            }
        }
    }

    /// White balance gains follow the camera while WB mode is Auto.
    var whiteBalanceIsAuto: Bool { value(.wbMode) == 1 }

    /// Replace remembered values with what the camera reports, where it can.
    func readPrivateValues() async {
        guard let camera = microscope, camera.knownControlProfile else { return }
        do {
            let values = try await usb.read(PrivateSetting.readable, on: camera)
            privateValues.merge(values) { $1 }
            savePrivateValues()
        } catch {
            show(error)
        }
    }

    private var privateKey: String? {
        microscope.map { "private.\($0.serial ?? $0.portID)" }
    }

    private func loadPrivateValues() {
        guard let key = privateKey, let stored = defaults.dictionary(forKey: key) as? [String: Int] else {
            privateValues = [:]
            return
        }
        privateValues = Dictionary(uniqueKeysWithValues: stored.compactMap { key, value in
            PrivateSetting(rawValue: key).map { ($0, value) }
        })
    }

    private func savePrivateValues() {
        guard let key = privateKey else { return }
        defaults.set(Dictionary(uniqueKeysWithValues: privateValues.map { ($0.rawValue, $1) }), forKey: key)
    }

    // MARK: Coalesced writes

    /// Latest value wins: while a write for a key is on the wire, newer values
    /// replace each other, so dragging a slider never queues stale USB writes.
    private func enqueue(_ key: WriteKey, _ value: Int) {
        pendingWrites[key] = value
        guard !writesInFlight.contains(key) else { return }
        writesInFlight.insert(key)
        Task { await drain(key) }
    }

    private func drain(_ key: WriteKey) async {
        defer { writesInFlight.remove(key) }
        while let value = pendingWrites.removeValue(forKey: key) {
            guard let camera = microscope else { return }
            do {
                switch key {
                case .direct(let setting):
                    let state = try await usb.set(setting, value, on: camera)
                    if pendingWrites[key] == nil { controls[setting] = state }
                case .privateSetting(let setting):
                    try await usb.set([(setting, value)], on: camera)
                    if setting == .autoExposure { await refreshControls() }
                    if setting == .wbMode, pendingWrites[key] == nil {
                        // Auto and ROI set new gains; show them once the camera has measured.
                        try? await Task.sleep(for: .seconds(1.5))
                        await refreshControls()
                    }
                }
            } catch {
                show(error)
                if case .direct = key { await refreshControls() }
            }
        }
    }

    // MARK: Capture

    private func newCaptureURL(extension ext: String) throws -> URL {
        let folder = captureFolder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = Date.now.formatted(.verbatim(
            "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) at \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)).\(minute: .twoDigits).\(second: .twoDigits)",
            timeZone: .current, calendar: .current))
        var url = folder.appending(path: "Loupe \(stamp).\(ext)")
        var index = 2
        while FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
            url = folder.appending(path: "Loupe \(stamp) \(index).\(ext)")
            index += 1
        }
        return url
    }

    func snap() {
        guard connection == .connected else { return }
        flashID += 1
        let format = snapFormat
        Task {
            do {
                let url = try newCaptureURL(extension: format.type.preferredFilenameExtension ?? format.rawValue)
                try await engine.snap(to: url, format: format)
                toast = Toast(message: "Saved \(url.lastPathComponent)", url: url)
            } catch {
                show(error)
            }
        }
    }

    func toggleRecording() {
        if isRecording {
            engine.stopRecording()
            return
        }
        guard connection == .connected else { return }
        do {
            let url = try newCaptureURL(extension: "mov")
            engine.startRecording(to: url, codec: videoCodec)
            recordingStarted = .now
        } catch {
            show(error)
        }
    }

    private func recordingFinished(url: URL, error: Error?) {
        recordingStarted = nil
        if let error {
            show(error)
        } else {
            toast = Toast(message: "Saved \(url.lastPathComponent)", url: url)
        }
    }

    func chooseCaptureFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = captureFolder
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url { captureFolder = url }
    }

    func revealCaptureFolder() {
        try? FileManager.default.createDirectory(at: captureFolder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(captureFolder)
    }

    func show(_ error: Error) {
        toast = Toast(message: error.localizedDescription, isError: true)
    }
}
