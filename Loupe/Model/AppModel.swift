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
    private(set) var recordingURL: URL?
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
    private var recordingStartWaiters: [CheckedContinuation<URL, Error>] = []
    private var recordingWaiters: [CheckedContinuation<URL, Error>] = []

    private enum WriteKey: Hashable {
        case direct(DirectSetting)
        case privateSetting(PrivateSetting)
    }

    init() {
        engine.onStats = { [weak self] in self?.stats = $0 }
        engine.onRecordingStarted = { [weak self] url in self?.recordingDidStart(url: url) }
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
        guard mode != activeMode, !isRecording else { return }
        Task {
            do { try await switchMode(to: mode) } catch { show(error) }
        }
    }

    func switchMode(to mode: VideoMode) async throws {
        guard let uniqueID = microscope?.captureUniqueID, connection == .connected else {
            throw DeviceError("No microscope is connected")
        }
        guard !isRecording else { throw DeviceError("Stop recording before changing the resolution") }
        guard mode != activeMode else { return }
        defaults.set(mode.id, forKey: "videoMode")
        try await engine.start(uniqueID: uniqueID, mode: mode)
        activeMode = mode
    }

    // MARK: Direct controls

    func refreshControls() async {
        guard let camera = microscope, camera.knownControlProfile else {
            controls = [:]
            controlsError = microscope.map { "Unverified firmware \($0.firmwareString): controls are disabled" }
            return
        }
        do {
            try await loadControls(camera)
        } catch {
            controlsError = error.localizedDescription
        }
    }

    private func loadControls(_ camera: MicroscopeInfo) async throws {
        let states = try await usb.controls(camera)
        controls = Dictionary(uniqueKeysWithValues: states.map { ($0.setting, $0) })
        controlsError = nil
    }

    /// The connected microscope, if its controls are known.
    func controllableCamera() throws -> MicroscopeInfo {
        guard let camera = microscope else { throw DeviceError("No microscope is connected") }
        guard camera.knownControlProfile else {
            throw DeviceError("Unverified firmware \(camera.firmwareString): controls are disabled")
        }
        return camera
    }

    /// Read every direct and readable private setting from the camera.
    func reloadFromCamera() async throws {
        let camera = try controllableCamera()
        try await loadControls(camera)
        try await loadPrivateValuesFromCamera(camera)
    }

    /// Write one direct setting and wait for the camera to confirm it.
    func write(_ setting: DirectSetting, _ value: Int) async throws -> ControlState {
        let camera = try controllableCamera()
        pendingWrites[.direct(setting)] = nil
        do {
            let state = try await usb.set(setting, value, on: camera)
            controls[setting] = state
            return state
        } catch {
            await refreshControls()
            throw error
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
        let writable = settings.filter { controls[$0]?.writable == true }
        guard microscope != nil, !writable.isEmpty else { return }
        Task {
            do { _ = try await resetNow(writable) } catch { show(error) }
        }
    }

    /// Reset direct settings to the camera's GET_DEF values.
    func resetNow(_ settings: [DirectSetting]) async throws -> [ControlState] {
        let camera = try controllableCamera()
        var states: [ControlState] = []
        do {
            for setting in settings {
                pendingWrites[.direct(setting)] = nil
                let state = try await usb.reset(setting, on: camera)
                controls[setting] = state
                states.append(state)
            }
        } catch {
            await refreshControls()
            throw error
        }
        return states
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
        let changes = settings.compactMap { setting in setting.recordedDefault.map { (setting, $0) } }
        guard microscope != nil, !changes.isEmpty else { return }
        Task {
            do { _ = try await write(changes) } catch { show(error) }
        }
    }

    /// Write private settings, then read back the ones the camera reports.
    /// Returns the values read back.
    @discardableResult
    func write(_ changes: [(PrivateSetting, Int)]) async throws -> [PrivateSetting: Int] {
        let camera = try controllableCamera()
        for (setting, _) in changes { pendingWrites[.privateSetting(setting)] = nil }
        try await usb.set(changes, on: camera)
        for (setting, value) in changes { privateValues[setting] = value }
        savePrivateValues()
        let readable = changes.map(\.0).filter(PrivateSetting.readable.contains)
        let readBack = readable.isEmpty ? [:] : try await usb.read(readable, on: camera)
        privateValues.merge(readBack) { $1 }
        savePrivateValues()
        await refreshAfterWriting(changes.map(\.0))
        return readBack
    }

    /// Auto exposure and white balance modes change direct controls.
    private func refreshAfterWriting(_ settings: [PrivateSetting]) async {
        if settings.contains(.wbMode) {
            // Auto and ROI set new gains; show them once the camera has measured.
            try? await Task.sleep(for: .seconds(1.5))
            await refreshControls()
        } else if settings.contains(.autoExposure) {
            await refreshControls()
        }
    }

    func autofocusOnce() {
        Task {
            do { _ = try await runAutofocus() } catch { show(error) }
        }
    }

    func resetFocusToCMount() {
        Task {
            do { _ = try await runFocusReset() } catch { show(error) }
        }
    }

    /// One Push AF, followed until the sensor settles. Returns the final focus.
    func runAutofocus() async throws -> Int {
        try await runFocusCommand { try await self.usb.autofocusOnce($0) }
    }

    /// Conjugate calibration, back to the C-mount position. Returns the final focus.
    func runFocusReset() async throws -> Int {
        try await runFocusCommand { try await self.usb.resetFocusToCMount($0) }
    }

    /// Send a camera-driven focus command, then follow the sensor until it
    /// settles so the slider moves with it.
    private func runFocusCommand(_ command: (MicroscopeInfo) async throws -> Void) async throws -> Int {
        let camera = try controllableCamera()
        guard !isAutofocusing else { throw DeviceError("Focus is already moving") }
        isAutofocusing = true
        defer { isAutofocusing = false }
        try await command(camera)
        return try await followFocus(on: camera)
    }

    /// One Push AF pauses up to about 0.8 s between scan passes, so the
    /// position must hold for longer than that before it counts as settled.
    private func followFocus(on camera: MicroscopeInfo) async throws -> Int {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(10)
        var last = controls[.focus]?.value
        var settledSince = clock.now
        while clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(120))
            let value = try await usb.value(.focus, on: camera)
            if value != last {
                last = value
                settledSince = clock.now
                controls[.focus]?.value = value
            } else if clock.now - settledSince > .seconds(1.5) {
                break
            }
        }
        guard let last else { throw DeviceError("Focus position is unknown") }
        return last
    }

    /// White balance gains follow the camera while WB mode is Auto.
    var whiteBalanceIsAuto: Bool { value(.wbMode) == 1 }

    /// Replace remembered values with what the camera reports, where it can.
    func readPrivateValues() async {
        guard let camera = microscope, camera.knownControlProfile else { return }
        do {
            try await loadPrivateValuesFromCamera(camera)
        } catch {
            show(error)
        }
    }

    private func loadPrivateValuesFromCamera(_ camera: MicroscopeInfo) async throws {
        let values = try await usb.read(PrivateSetting.readable, on: camera)
        privateValues.merge(values) { $1 }
        savePrivateValues()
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
                    if pendingWrites[key] == nil { await refreshAfterWriting([setting]) }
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
        Task {
            do {
                let url = try await snapNow()
                toast = Toast(message: "Saved \(url.lastPathComponent)", url: url)
            } catch {
                show(error)
            }
        }
    }

    /// Save the next frame in the chosen snap format. Returns the file.
    func snapNow() async throws -> URL {
        try await save(try await grabFrame())
    }

    /// Write a frame to the capture folder in the chosen snap format.
    func save(_ image: CGImage) async throws -> URL {
        let format = snapFormat
        let url = try newCaptureURL(extension: format.type.preferredFilenameExtension ?? format.rawValue)
        try await CaptureEngine.write(image, to: url, format: format)
        return url
    }

    /// The next frame at the live resolution, with the viewer's snap flash.
    func grabFrame() async throws -> CGImage {
        if case .failed(let message) = connection { throw DeviceError("The camera stream is not running: \(message)") }
        guard connection == .connected else { throw DeviceError("No microscope is connected") }
        flashID += 1
        return try await engine.grab()
    }

    func toggleRecording() {
        if isRecording {
            engine.stopRecording()
            return
        }
        guard connection == .connected else { return }
        Task {
            do { _ = try await startRecording() } catch { show(error) }
        }
    }

    /// Start recording into the capture folder, returning once frames are
    /// being written (about a second later). Returns the movie's file.
    func startRecording() async throws -> URL {
        guard connection == .connected else { throw DeviceError("No microscope is connected") }
        guard !isRecording else { throw DeviceError("Already recording") }
        let url = try newCaptureURL(extension: "mov")
        recordingStarted = .now
        recordingURL = url
        Task {
            try? await Task.sleep(for: .seconds(10))
            guard recordingURL == url, !recordingStartWaiters.isEmpty else { return }
            recordingStarted = nil
            recordingURL = nil
            let waiters = recordingStartWaiters
            recordingStartWaiters = []
            waiters.forEach { $0.resume(throwing: DeviceError("The recording did not start")) }
        }
        return try await withCheckedThrowingContinuation { continuation in
            recordingStartWaiters.append(continuation)
            engine.startRecording(to: url, codec: videoCodec)
        }
    }

    private func recordingDidStart(url: URL) {
        guard url == recordingURL else { return }
        recordingStarted = .now
        let waiters = recordingStartWaiters
        recordingStartWaiters = []
        waiters.forEach { $0.resume(returning: url) }
    }

    /// Stop recording and wait for the movie to be written.
    func stopRecording() async throws -> URL {
        guard isRecording else { throw DeviceError("Not recording") }
        let url = recordingURL
        Task {
            // AVFoundation reports every finished recording; this only guards
            // against one that never started.
            try? await Task.sleep(for: .seconds(15))
            guard recordingURL == url, !recordingWaiters.isEmpty else { return }
            recordingStarted = nil
            recordingURL = nil
            failRecordingWaiters(DeviceError("The recording did not finish"))
        }
        return try await withCheckedThrowingContinuation { continuation in
            recordingWaiters.append(continuation)
            engine.stopRecording()
        }
    }

    private func failRecordingWaiters(_ error: Error) {
        let waiters = recordingWaiters
        recordingWaiters = []
        waiters.forEach { $0.resume(throwing: error) }
    }

    private func recordingFinished(url: URL, error: Error?) {
        recordingStarted = nil
        recordingURL = nil
        let waiters = recordingWaiters
        recordingWaiters = []
        let startWaiters = recordingStartWaiters
        recordingStartWaiters = []
        startWaiters.forEach { $0.resume(throwing: error ?? DeviceError("The recording stopped before it started")) }
        if let error {
            waiters.forEach { $0.resume(throwing: error) }
            show(error)
        } else {
            waiters.forEach { $0.resume(returning: url) }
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
