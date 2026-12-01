import Foundation

/// Direct and private controls over USB. Each call is blocking I/O, so calls
/// run one at a time on a private queue, and each takes the same advisory
/// lock as touptek-mcp so the app and a running server never interleave.
nonisolated final class MicroscopeController: Sendable {
    private let queue = DispatchQueue(label: "microscope.usb", qos: .userInitiated)

    // UVC class requests on interface 0.
    private static let getType: UInt8 = 0xa1
    private static let setType: UInt8 = 0x21
    private enum Request: UInt8 {
        case setCur = 0x01, getCur = 0x81, getMin = 0x82, getMax = 0x83, getRes = 0x84, getInfo = 0x86, getDef = 0x87
    }

    // MARK: Public API

    func list() async -> [MicroscopeInfo] {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: USBDevice.list()) }
        }
    }

    func controls(_ camera: MicroscopeInfo) async throws -> [ControlState] {
        try await run(camera) { device in
            try DirectSetting.allCases.map { try Self.state($0, device) }
        }
    }

    /// Validate, write, and confirm by readback; restore the previous value on failure.
    func set(_ setting: DirectSetting, _ value: Int, on camera: MicroscopeInfo) async throws -> ControlState {
        try await run(camera) { device in
            var state = try Self.state(setting, device)
            try Self.validate(state, value)
            do {
                try Self.checkedWrite(setting, value, device)
            } catch {
                // The write may have reached the device before the error.
                let restored = (try? Self.checkedWrite(setting, state.value, device)) != nil
                throw DeviceError("\(error.localizedDescription)\(restored ? " Restored \(state.value)." : " Restoring \(state.value) also failed.")")
            }
            state.value = value
            return state
        }
    }

    /// Reset to the device-advertised GET_DEF value.
    func reset(_ setting: DirectSetting, on camera: MicroscopeInfo) async throws -> ControlState {
        let value = try await run(camera) { try Self.state(setting, $0).default }
        return try await set(setting, value, on: camera)
    }

    /// Command-select/data pairs. No readback exists for private settings.
    func set(_ changes: [(PrivateSetting, Int)], on camera: MicroscopeInfo) async throws {
        for (setting, value) in changes where !setting.range.contains(value) {
            throw DeviceError("\(setting.rawValue)=\(value) is outside the recorded range \(setting.range)")
        }
        try await run(camera) { device in
            for (setting, value) in changes {
                try Self.writePair(device, selector: 0x0f, setting.command)
                Thread.sleep(forTimeInterval: 0.002)
                try Self.writePair(device, selector: 0x0b, UInt16(value))
                if setting.hasTrailer {
                    Thread.sleep(forTimeInterval: 0.002)
                    try Self.writePair(device, selector: 0x0f, 0x23)
                }
            }
        }
    }

    /// Current values of `PrivateSetting.readable`: select the command, then
    /// read the data selector. Selecting alone does not change the setting.
    func read(_ settings: [PrivateSetting], on camera: MicroscopeInfo) async throws -> [PrivateSetting: Int] {
        try await run(camera) { device in
            var values: [PrivateSetting: Int] = [:]
            for setting in settings {
                try Self.writePair(device, selector: 0x0f, setting.command)
                Thread.sleep(forTimeInterval: 0.002)
                var bytes = [UInt8](repeating: 0, count: 2)
                let count = try device.request(type: Self.getType, request: Request.getCur.rawValue,
                                               value: 0x0b << 8, index: 0x0100, data: &bytes)
                guard count == 2 else { throw DeviceError("Short read of \(setting.rawValue) (\(count)/2 bytes)") }
                let value = Int(UInt16(bytes[0]) | UInt16(bytes[1]) << 8)
                if setting.range.contains(value) { values[setting] = value }
            }
            return values
        }
    }

    /// One Push AF, `af_mode ← 2`: a contrast scan of about 3 s that leaves
    /// the sensor at the sharpest position. Verified 2026-12-01.
    func autofocusOnce(_ camera: MicroscopeInfo) async throws {
        try await set([(.afMode, 2)], on: camera)
    }

    /// Conjugate calibration, `af_mode ← 3`: returns the sensor to the standard
    /// C-mount position (focus 288). Matches ToupTek's SDK numbering.
    func resetFocusToCMount(_ camera: MicroscopeInfo) async throws {
        try await set([(.afMode, 3)], on: camera)
    }

    /// Current value of one direct control, without range queries.
    func value(_ setting: DirectSetting, on camera: MicroscopeInfo) async throws -> Int {
        try await run(camera) { try Self.read(.getCur, setting, $0) }
    }

    // MARK: Execution

    private func run<T: Sendable>(_ camera: MicroscopeInfo, _ work: @escaping @Sendable (USBDevice) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result {
                    try withExtendedLifetime(ProcessLock()) { _ in try work(USBDevice(camera)) }
                })
            }
        }
    }

    // MARK: Direct controls

    private static func index(_ setting: DirectSetting) -> UInt16 {
        UInt16(setting.uvc.unit.rawValue) << 8 // | interface 0
    }

    private static func read(_ request: Request, _ setting: DirectSetting, _ device: USBDevice) throws -> Int {
        var bytes = [UInt8](repeating: 0, count: 2)
        let count = try device.request(type: getType, request: request.rawValue, value: UInt16(setting.uvc.selector) << 8,
                                       index: index(setting), data: &bytes)
        guard count == 2 else { throw DeviceError("Short UVC response for \(setting.title) (\(count)/2 bytes)") }
        let raw = UInt16(bytes[0]) | UInt16(bytes[1]) << 8
        return setting.uvc.signed ? Int(Int16(bitPattern: raw)) : Int(raw)
    }

    private static func state(_ setting: DirectSetting, _ device: USBDevice) throws -> ControlState {
        var info: [UInt8] = [0]
        try device.request(type: getType, request: Request.getInfo.rawValue, value: UInt16(setting.uvc.selector) << 8,
                           index: index(setting), data: &info)
        // D0 GET and D1 SET supported; D2 disabled by automatic mode, D5 by commit state.
        let writable = info[0] & 0b11 == 0b11 && info[0] & (1 << 2 | 1 << 5) == 0
        return ControlState(
            setting: setting, writable: writable,
            min: try read(.getMin, setting, device), max: try read(.getMax, setting, device),
            step: Swift.max(1, try read(.getRes, setting, device)),
            default: try read(.getDef, setting, device), value: try read(.getCur, setting, device))
    }

    private static func validate(_ state: ControlState, _ value: Int) throws {
        guard state.writable else { throw DeviceError("\(state.setting.title) is not writable right now (automatic mode?)") }
        guard (state.min...state.max).contains(value), (value - state.min) % state.step == 0 else {
            throw DeviceError("\(state.setting.title)=\(value) is outside \(state.min)…\(state.max) step \(state.step)")
        }
    }

    /// Write, then read back until the value matches or the setting's settle time passes.
    private static func checkedWrite(_ setting: DirectSetting, _ value: Int, _ device: USBDevice) throws {
        let raw = setting.uvc.signed ? UInt16(bitPattern: Int16(value)) : UInt16(value)
        var bytes = [UInt8(raw & 0xff), UInt8(raw >> 8)]
        let count = try device.request(type: setType, request: Request.setCur.rawValue, value: UInt16(setting.uvc.selector) << 8,
                                       index: index(setting), data: &bytes)
        guard count == 2 else { throw DeviceError("Short UVC write (\(count)/2 bytes)") }
        let deadline = ContinuousClock.now + setting.settleTimeout
        var actual = try read(.getCur, setting, device)
        while actual != value, ContinuousClock.now < deadline {
            Thread.sleep(forTimeInterval: 0.02)
            actual = try read(.getCur, setting, device)
        }
        guard actual == value else {
            throw DeviceError("\(setting.title): requested \(value), camera reports \(actual). Automatic mode may be overriding it.")
        }
    }

    // MARK: Private commands

    private static func writePair(_ device: USBDevice, selector: UInt16, _ value: UInt16) throws {
        var bytes = [UInt8(value & 0xff), UInt8(value >> 8)]
        let count = try device.request(type: setType, request: 0x01, value: selector << 8, index: 0x0100, data: &bytes)
        guard count == 2 else { throw DeviceError("Short USB write (\(count)/2 bytes); later changes were not sent") }
    }
}

/// The advisory cross-process lock touptek-mcp takes around hardware operations.
nonisolated private final class ProcessLock {
    private let fd: Int32

    init() throws {
        let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("touptek-bridge.lock")
        fd = open(path, O_RDWR | O_CREAT, 0o600)
        guard fd >= 0 else { throw DeviceError("Could not open \(path)") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw DeviceError("touptek-mcp is using the microscope; try again in a moment")
        }
    }

    deinit {
        flock(fd, LOCK_UN)
        close(fd)
    }
}
