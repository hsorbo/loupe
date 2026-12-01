@preconcurrency import AVFoundation
import CoreImage
import ImageIO
import UniformTypeIdentifiers

nonisolated struct VideoMode: Hashable, Identifiable, Sendable {
    let width: Int32
    let height: Int32
    let maxFrameRate: Double

    var id: String { "\(width)x\(height)" }
    var label: String { "\(width) × \(height)" }
    var pixels: Int { Int(width) * Int(height) }
}

nonisolated enum SnapFormat: String, CaseIterable, Identifiable, Sendable {
    case png, tiff, jpeg, heic

    var id: String { rawValue }
    var label: String { rawValue.uppercased() }
    var type: UTType {
        switch self {
        case .png: .png
        case .tiff: .tiff
        case .jpeg: .jpeg
        case .heic: .heic
        }
    }
}

nonisolated enum VideoCodec: String, CaseIterable, Identifiable, Sendable {
    case hevc, h264

    var id: String { rawValue }
    var label: String { self == .hevc ? "HEVC" : "H.264" }
    var type: AVVideoCodecType { self == .hevc ? .hevc : .h264 }
}

/// Live statistics reported from the frame queue.
nonisolated struct StreamStats: Equatable, Sendable {
    var width: Int32 = 0
    var height: Int32 = 0
    var fps: Double = 0
}

/// A delivered frame handed from the frame queue to one snap. The buffer is
/// only read after hand-off.
nonisolated struct Frame: @unchecked Sendable {
    let buffer: CVPixelBuffer
}

/// Resumes a frame continuation once: with the frame, or on timeout.
nonisolated private final class FrameWaiter: @unchecked Sendable {
    private let lock = NSLock()
    var continuation: CheckedContinuation<Frame, Error>?

    func resume(with result: Result<Frame, Error>) {
        lock.withLock {
            defer { continuation = nil }
            return continuation
        }?.resume(with: result)
    }
}

/// Owns the AVCaptureSession. All session and device configuration happens
/// on `sessionQueue`; sample buffers arrive on `frameQueue`.
nonisolated final class CaptureEngine: NSObject, @unchecked Sendable {
    let session = AVCaptureSession()

    private let sessionQueue = DispatchQueue(label: "capture.session")
    private let frameQueue = DispatchQueue(label: "capture.frames", qos: .userInitiated)
    private let videoOutput = AVCaptureVideoDataOutput()
    private let movieOutput = AVCaptureMovieFileOutput()
    private let ciContext = CIContext()
    private var input: AVCaptureDeviceInput?
    /// Held while streaming: AVFoundation otherwise reverts UVC cameras to its
    /// 1080p preset whenever the session reconfigures, e.g. to start recording.
    private var lockedDevice: AVCaptureDevice?

    // Frame-queue state.
    private var pendingSnaps: [(Frame) -> Void] = []
    private let snapLock = NSLock()
    private var frameCount = 0
    private var windowStart = CACurrentMediaTime()
    private var lastStats = StreamStats()

    /// Called on the main actor about once per second while streaming.
    var onStats: (@MainActor (StreamStats) -> Void)?
    /// Called on the main actor when the first frames of a recording are written.
    var onRecordingStarted: (@MainActor (URL) -> Void)?
    /// Called on the main actor when a recording finishes.
    var onRecordingFinished: (@MainActor (URL, Error?) -> Void)?

    override init() {
        super.init()
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: frameQueue)
    }

    // MARK: Permission

    static func requestAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: true
        case .notDetermined: await AVCaptureDevice.requestAccess(for: .video)
        default: false
        }
    }

    // MARK: Devices and modes

    static func device(uniqueID: String) -> AVCaptureDevice? {
        AVCaptureDevice(uniqueID: uniqueID)
    }

    /// Distinct resolutions, largest first, each with its best frame rate.
    static func modes(of device: AVCaptureDevice) -> [VideoMode] {
        var best: [String: VideoMode] = [:]
        for format in device.formats {
            let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let rate = format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
            let mode = VideoMode(width: size.width, height: size.height, maxFrameRate: rate)
            if (best[mode.id]?.maxFrameRate ?? -1) < rate { best[mode.id] = mode }
        }
        return best.values.sorted { $0.pixels > $1.pixels }
    }

    /// The device format for a mode: highest frame rate, preferring 4:2:0.
    private static func format(for mode: VideoMode, on device: AVCaptureDevice) -> AVCaptureDevice.Format? {
        device.formats
            .filter {
                let size = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
                return size.width == mode.width && size.height == mode.height
            }
            .max { a, b in
                func score(_ f: AVCaptureDevice.Format) -> Double {
                    let rate = f.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
                    let subtype = CMFormatDescriptionGetMediaSubType(f.formatDescription)
                    return rate + (subtype == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ? 0.5 : 0)
                }
                return score(a) < score(b)
            }
    }

    // MARK: Session

    /// Attach the device and stream in `mode`. The format is applied after the
    /// outputs are attached, and the device stays locked for configuration
    /// while streaming, otherwise AVFoundation reverts UVC cameras to its
    /// 1080p preset (at startRunning, and again when recording starts).
    func start(uniqueID: String, mode: VideoMode?) async throws {
        try await perform { [self] in
            guard let device = Self.device(uniqueID: uniqueID) else {
                throw DeviceError("Microscope camera is not available to AVFoundation")
            }
            if session.isRunning { session.stopRunning() }
            releaseDevice()
            session.beginConfiguration()
            var committed = false
            defer { if !committed { session.commitConfiguration() } }
            if let input { session.removeInput(input) }
            input = nil
            let newInput = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(newInput) else {
                throw DeviceError("The camera is busy or unavailable")
            }
            session.addInput(newInput)
            input = newInput
            for output in [videoOutput, movieOutput] as [AVCaptureOutput]
            where !session.outputs.contains(output) && session.canAddOutput(output) {
                session.addOutput(output)
            }
            try device.lockForConfiguration()
            lockedDevice = device
            if let mode, let format = Self.format(for: mode, on: device) {
                device.activeFormat = format
                if let range = format.videoSupportedFrameRateRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate }) {
                    device.activeVideoMinFrameDuration = range.minFrameDuration
                }
            }
            session.commitConfiguration()
            committed = true
            session.startRunning()
        }
    }

    func stop() {
        sessionQueue.async { [self] in
            if movieOutput.isRecording { movieOutput.stopRecording() }
            session.stopRunning()
            releaseDevice()
        }
    }

    private func releaseDevice() {
        lockedDevice?.unlockForConfiguration()
        lockedDevice = nil
    }

    private func perform(_ work: @escaping @Sendable () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            sessionQueue.async {
                do {
                    try work()
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: Snap

    /// The next delivered frame at the live resolution.
    @concurrent func grab(timeout: Duration = .seconds(5)) async throws -> CGImage {
        let waiter = FrameWaiter()
        let frame = try await withCheckedThrowingContinuation { continuation in
            waiter.continuation = continuation
            snapLock.withLock { pendingSnaps.append { waiter.resume(with: .success($0)) } }
            Task {
                try? await Task.sleep(for: timeout)
                waiter.resume(with: .failure(DeviceError("The camera delivered no frame")))
            }
        }
        let image = CIImage(cvPixelBuffer: frame.buffer)
        guard let cgImage = ciContext.createCGImage(image, from: image.extent) else {
            throw DeviceError("Could not convert the frame")
        }
        return cgImage
    }

    @concurrent static func write(_ image: CGImage, to url: URL, format: SnapFormat) async throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, format.type.identifier as CFString, 1, nil) else {
            throw DeviceError("Could not create \(url.lastPathComponent)")
        }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.95]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw DeviceError("Could not write \(url.lastPathComponent)")
        }
    }

    /// JPEG bytes, scaled down so neither side exceeds `maxDimension` (0 keeps the size).
    @concurrent static func jpeg(_ image: CGImage, maxDimension: Int, quality: Double = 0.9) async throws
        -> (data: Data, width: Int, height: Int) {
        var image = image
        let longest = max(image.width, image.height)
        if maxDimension > 0, longest > maxDimension {
            let scale = Double(maxDimension) / Double(longest)
            let width = Int((Double(image.width) * scale).rounded())
            let height = Int((Double(image.height) * scale).rounded())
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
                throw DeviceError("Could not scale the frame")
            }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let scaled = context.makeImage() else { throw DeviceError("Could not scale the frame") }
            image = scaled
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw DeviceError("Could not encode the frame")
        }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw DeviceError("Could not encode the frame") }
        return (data as Data, image.width, image.height)
    }

    // MARK: Record

    func startRecording(to url: URL, codec: VideoCodec) {
        sessionQueue.async { [self] in
            guard !movieOutput.isRecording, let connection = movieOutput.connection(with: .video) else { return }
            movieOutput.setOutputSettings([AVVideoCodecKey: codec.type], for: connection)
            movieOutput.startRecording(to: url, recordingDelegate: self)
        }
    }

    func stopRecording() {
        sessionQueue.async { [self] in
            if movieOutput.isRecording { movieOutput.stopRecording() }
        }
    }
}

nonisolated extension CaptureEngine: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if let pixelBuffer = sampleBuffer.imageBuffer {
            let snaps = snapLock.withLock {
                defer { pendingSnaps.removeAll() }
                return pendingSnaps
            }
            snaps.forEach { $0(Frame(buffer: pixelBuffer)) }
        }

        frameCount += 1
        let now = CACurrentMediaTime()
        guard now - windowStart >= 1 else { return }
        var stats = StreamStats(fps: Double(frameCount) / (now - windowStart))
        if let format = sampleBuffer.formatDescription {
            let size = CMVideoFormatDescriptionGetDimensions(format)
            (stats.width, stats.height) = (size.width, size.height)
        }
        frameCount = 0
        windowStart = now
        guard stats != lastStats else { return }
        lastStats = stats
        if let onStats {
            Task { @MainActor in onStats(stats) }
        }
    }
}

nonisolated extension CaptureEngine: AVCaptureFileOutputRecordingDelegate {
    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL, from connections: [AVCaptureConnection]) {
        if let onRecordingStarted {
            Task { @MainActor in onRecordingStarted(fileURL) }
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL, from connections: [AVCaptureConnection], error: Error?) {
        // AVFoundation reports a stop by request as an error with "finished successfully".
        let succeeded = (error as NSError?)?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool ?? (error == nil)
        let reported = succeeded ? nil : error.map { DeviceError($0.localizedDescription) }
        if let onRecordingFinished {
            Task { @MainActor in onRecordingFinished(outputFileURL, reported) }
        }
    }
}
