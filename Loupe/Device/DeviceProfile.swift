import Foundation

// The X5FCAM4K8MPA device profile, from captured ToupLite traffic. These
// tables mirror touptek-mcp in https://github.com/hsorbo/touptek-bridge
// (mcp/src/controls.rs and mcp/src/protocol.rs; mcp/README.md documents them).

nonisolated struct DeviceError: LocalizedError, Sendable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

nonisolated enum DeviceProfile {
    static let vendorID = 0xa547
    static let productID = 0x000b
    /// Control mappings are established only for this firmware revision.
    static let firmware = 0x0419
}

/// UVC entity on the video-control interface (interface 0).
nonisolated enum UVCUnit: UInt8, Sendable {
    case cameraTerminal = 1
    case processingUnit = 2
}

/// Direct controls: microscope functions carried by misleadingly named UVC
/// controls. Values, ranges and defaults are read from the camera.
nonisolated enum DirectSetting: String, CaseIterable, Sendable {
    case focus
    case exposureTime = "exposure_time"
    case gain
    case wbRed = "wb_red"
    case wbGreen = "wb_green"
    case wbBlue = "wb_blue"

    var title: String {
        switch self {
        case .focus: "Focus"
        case .exposureTime: "Exposure Time"
        case .gain: "Gain"
        case .wbRed: "Red"
        case .wbGreen: "Green"
        case .wbBlue: "Blue"
        }
    }

    /// The nominal UVC control that actually carries this function.
    var uvc: (unit: UVCUnit, selector: UInt8, signed: Bool) {
        switch self {
        case .focus: (.processingUnit, 0x01, false)        // backlight_compensation
        case .exposureTime: (.processingUnit, 0x02, true)  // brightness
        case .gain: (.processingUnit, 0x04, false)         // gain
        case .wbRed: (.cameraTerminal, 0x06, false)        // focus_absolute
        case .wbGreen: (.processingUnit, 0x03, false)      // contrast
        case .wbBlue: (.processingUnit, 0x08, false)       // sharpness
        }
    }

    /// How long readback may lag a write. The focus motor reports its old
    /// position until it arrives: about 0.1 s for one step, 1.1 s for 512 units.
    var settleTimeout: Duration {
        self == .focus ? .seconds(4) : .zero
    }
}

nonisolated struct ControlState: Sendable, Equatable {
    let setting: DirectSetting
    let writable: Bool
    let min: Int
    let max: Int
    let step: Int
    let `default`: Int
    var value: Int
}

/// Private commands: write-only, no readback.
nonisolated enum PrivateSetting: String, CaseIterable, Sendable {
    case hflip, vflip
    case exposureTarget = "exposure_target"
    case denoise
    case wbMode = "wb_mode"
    case autoExposure = "auto_exposure"
    case sharpness, saturation, gamma, contrast, brightness, antiflicker
    case colorMode = "color_mode"
    case afMode = "af_mode"
    case bitrate

    var title: String {
        switch self {
        case .hflip: "Horizontal"
        case .vflip: "Vertical"
        case .exposureTarget: "Exposure Target"
        case .denoise: "Denoise"
        case .autoExposure: "Auto Exposure"
        case .sharpness: "Sharpness"
        case .saturation: "Saturation"
        case .gamma: "Gamma"
        case .contrast: "Contrast"
        case .brightness: "Brightness"
        case .bitrate: "Bitrate"
        case .wbMode, .antiflicker, .colorMode, .afMode: "Mode"
        }
    }

    var command: UInt16 {
        switch self {
        case .hflip: 0x02
        case .vflip: 0x03
        case .exposureTarget: 0x04
        case .denoise: 0x05
        case .wbMode: 0x10
        case .autoExposure: 0x13
        case .sharpness: 0x16
        case .saturation: 0x17
        case .gamma: 0x18
        case .contrast: 0x19
        case .brightness: 0x1a
        case .antiflicker: 0x1b
        case .colorMode: 0x20
        case .afMode: 0x22
        case .bitrate: 0x32
        }
    }

    /// Conservative envelope of recorded values, not validated firmware ranges.
    var range: ClosedRange<Int> {
        switch self {
        case .hflip, .vflip, .autoExposure, .colorMode: 0...1
        case .wbMode, .antiflicker: 0...2
        case .afMode: 0...3
        case .exposureTarget: 6...15
        case .denoise: 2...10
        case .sharpness: 20...24
        case .saturation: 30...60
        case .gamma: 1...11
        case .contrast: 50...60
        case .brightness: 27...50
        case .bitrate: 13...20
        }
    }

    /// Values captured from ToupLite's Defaults buttons.
    var recordedDefault: Int? {
        switch self {
        case .exposureTarget: 6
        case .denoise: 10
        case .autoExposure: 1
        case .sharpness: 20
        case .saturation: 50
        case .gamma: 10
        case .brightness: 50
        case .bitrate: 20
        default: nil
        }
    }

    /// Settings whose current value can be read back: selecting the command,
    /// then GET_CUR on the data selector, returns its value. Each was checked
    /// against the scope's own menu or by write/readback/restore (2026-12-02).
    /// `af_mode` is excluded: it triggers actions, and always reads 4.
    static let readable: [PrivateSetting] = allCases.filter { $0 != .afMode }

    /// Flips are followed by command 0x23, whose meaning is unknown.
    var hasTrailer: Bool { self == .hflip || self == .vflip }
}

nonisolated struct MicroscopeInfo: Sendable, Equatable, Identifiable {
    /// IOKit location of the USB device; identifies it across reconnects.
    let locationID: UInt32
    let firmware: Int
    let product: String?
    let serial: String?

    var id: UInt32 { locationID }
    var name: String { product ?? "Microscope" }
    var knownControlProfile: Bool { firmware == DeviceProfile.firmware }
    var firmwareString: String { String(format: "%04x", firmware) }

    /// USB port in Linux sysfs style, `bus-port.port`, as touptek-mcp reports it.
    var portID: String {
        let bus = locationID >> 24
        let ports = (0..<6).map { (locationID >> (20 - 4 * $0)) & 0xf }.prefix { $0 != 0 }
        return "\(bus)-" + ports.map(String.init).joined(separator: ".")
    }

    /// AVFoundation unique ID of a UVC camera: `0x<locationID><VID><PID>`.
    var captureUniqueID: String {
        String(format: "0x%x%04x%04x", locationID, DeviceProfile.vendorID, DeviceProfile.productID)
    }
}
