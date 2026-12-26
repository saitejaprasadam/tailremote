import AppKit
import AVFoundation
import CoreMedia
import ScreenCaptureKit

// Capture-card stand-in for one display.
//
// Some apps (Citrix's screen protection, for one) grey themselves out whenever
// macOS reports an active screen capture. When a display's HDMI also runs through a
// capture card, TailRemote can read the picture from the card instead: the video
// comes from the cable, macOS sees no screen capture, and mouse/keyboard input still
// goes to the real display exactly as before.
//
// Opt in per Mac:
//   defaults write com.reddawn.tailremote CaptureCardDisplay "UGREEN-UHD"   (display name, contains-match)
//   defaults write com.reddawn.tailremote CaptureCardDevice  "UGREEN"       (capture device name, contains-match)
// Remove the CaptureCardDisplay key to go back to normal screen capture.

/// What the session starts and stops: a ScreenCaptureKit stream or a capture card.
protocol CaptureStreamHandle: AnyObject {
    func begin() async throws
    func end() async throws
}

extension SCStream: CaptureStreamHandle {
    func begin() async throws { try await startCapture() }
    func end() async throws { try await stopCapture() }
}

enum CaptureCardConfig {
    static var displayName: String? {
        let value = UserDefaults.standard.string(forKey: "CaptureCardDisplay")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (value?.isEmpty ?? true) ? nil : value
    }

    static var deviceName: String {
        let value = UserDefaults.standard.string(forKey: "CaptureCardDevice")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (value?.isEmpty ?? true) ? "UGREEN" : value!
    }

    /// True when this display is set to be read from the capture card.
    @MainActor
    static func uses(_ displayID: CGDirectDisplayID) -> Bool {
        guard let name = displayName else { return false }
        return NSScreen.screens.contains { screen in
            let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            return number?.uint32Value == displayID && screen.localizedName.localizedCaseInsensitiveContains(name)
        }
    }
}

/// Plain-text log for the capture card: ~/Library/Logs/TailRemote/capturecard.log
enum CardLog {
    private static let queue = DispatchQueue(label: "TailRemote.capturecard.log")
    private static let url: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/TailRemote")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("capturecard.log")
    }()
    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    static func write(_ message: String) {
        let line = "[\(stamp.string(from: Date()))] \(message)\n"
        NSLog("Capture card: %@", message)
        queue.async {
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(Data(line.utf8))
                try? handle.close()
            } else {
                try? Data(line.utf8).write(to: url)
            }
        }
    }
}

/// One long-lived card session, shared by every TailRemote stream. A capture restart
/// (screen wake, display change, switching away and back) just swaps who receives
/// frames; the card itself keeps running, so the picture doesn't go black. It only
/// stops a few seconds after the last viewer leaves.
/// One TailRemote stream's hold on the shared card. Ending an old lease after a new
/// one started (a quick switch) must not cut the new stream's frames.
final class CaptureCardLease: CaptureStreamHandle {
    let card: CaptureCardStream
    let id = UUID()
    var pixelSize: (width: Int, height: Int) { card.pixelSize }

    init(card: CaptureCardStream, onFrame: @escaping (CVPixelBuffer, Int64) -> Void) {
        self.card = card
        card.setFrameHandler(onFrame, lease: id)
    }

    func begin() async throws { try await card.start() }
    func end() async throws { card.release(lease: id) }
}

final class CaptureCardStream: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private static var sharedCards: [String: CaptureCardStream] = [:]
    private static let sharedLock = NSLock()

    static func shared(deviceName: String) throws -> CaptureCardStream {
        try sharedLock.withLock {
            if let card = sharedCards[deviceName] { return card }
            let card = try CaptureCardStream(deviceName: deviceName)
            sharedCards[deviceName] = card
            return card
        }
    }

    private let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "TailRemote.capturecard", qos: .userInteractive)
    private let handlerLock = NSLock()
    private var frameHandler: ((CVPixelBuffer, Int64) -> Void)?
    private var handlerLease: UUID?
    private var pendingStop: DispatchWorkItem?
    private var lastSize = (width: 0, height: 0)
    private var lastFrameAt: CFAbsoluteTime = 0
    private var framesSinceLog = 0
    private var dropsSinceLog = 0
    private var lastStatsAt = Date()
    private(set) var pixelSize = (width: 1920, height: 1080)
    private var observers: [NSObjectProtocol] = []
    private var device: AVCaptureDevice?

    private init(deviceName: String) throws {
        super.init()

        let types: [AVCaptureDevice.DeviceType]
        if #available(macOS 14.0, *) {
            types = [.external]
        } else {
            types = [.externalUnknown]
        }
        let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified)
        guard let device = discovery.devices.first(where: {
            $0.localizedName.localizedCaseInsensitiveContains(deviceName)
        }) else {
            CardLog.write("device '\(deviceName)' not found")
            throw MediaError("Capture card '\(deviceName)' not found.")
        }

        self.device = device
        let input = try AVCaptureDeviceInput(device: device)
        session.beginConfiguration()
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            throw MediaError("Capture card '\(deviceName)' is busy.")
        }
        session.addInput(input)
        // Our own format, not a preset (a preset can pick a slower rate). Watchtower
        // locks the same 1080p60, so neither app makes the card switch.
        let lockResult = lockCaptureCardTo1080p60(device)
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            throw MediaError("Capture card '\(deviceName)' can't be read.")
        }
        session.addOutput(output)
        session.commitConfiguration()

        let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        if dims.width > 0, dims.height > 0 {
            pixelSize = (Int(dims.width) / 2 * 2, Int(dims.height) / 2 * 2)
        }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? Error
            CardLog.write("session runtime error: \(error?.localizedDescription ?? "unknown")")
        })
        observers.append(center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { _ in
            CardLog.write("session interrupted")
        })
        observers.append(center.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: nil) { _ in
            CardLog.write("session interruption ended")
        })
        CardLog.write("opened '\(device.localizedName)' format \(pixelSize.width)x\(pixelSize.height); \(lockResult)")
    }

    /// Who gets frames now (the newest TailRemote stream).
    func setFrameHandler(_ handler: @escaping (CVPixelBuffer, Int64) -> Void, lease: UUID) {
        CardLog.write("viewer stream attached \(lease.uuidString.prefix(8))")
        handlerLock.withLock {
            frameHandler = handler
            handlerLease = lease
        }
    }

    func start() async throws {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async {
                if let stop = self.pendingStop {
                    stop.cancel()
                    self.pendingStop = nil
                    CardLog.write("restart: kept the card running")
                }
                if !self.session.isRunning {
                    self.session.startRunning()   // blocks until running
                    // Starting the session can reset the frame rate to the device default
                    // (the card then runs at 20 fps). Lock it again now that it runs.
                    var rate = ""
                    if let device = self.device {
                        rate = lockCaptureCardTo1080p60(device)
                        let d = device.activeVideoMinFrameDuration
                        if d.isValid, d.value > 0 { rate += ", now \(Int((Double(d.timescale) / Double(d.value)).rounded())) fps" }
                    }
                    CardLog.write(self.session.isRunning ? "started; \(rate)" : "failed to start")
                }
                done.resume()
            }
        }
        guard session.isRunning else { throw MediaError("Capture card did not start.") }
    }

    /// Only the current lease stops the frames and schedules the card to stop.
    func release(lease: UUID) {
        let current = handlerLock.withLock { () -> Bool in
            guard handlerLease == lease else { return false }
            frameHandler = nil
            handlerLease = nil
            return true
        }
        CardLog.write("viewer stream ended \(lease.uuidString.prefix(8))\(current ? "" : " (already replaced)")")
        guard current else { return }
        queue.async {
            self.lastFrameAt = 0
            self.pendingStop?.cancel()
            let stop = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingStop = nil
                self.session.stopRunning()
                CardLog.write("stopped (no viewer for 4 s)")
            }
            self.pendingStop = stop
            self.queue.asyncAfter(deadline: .now() + 4, execute: stop)
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let image = sampleBuffer.imageBuffer else { return }
        let w = CVPixelBufferGetWidth(image), h = CVPixelBufferGetHeight(image)
        if w != lastSize.width || h != lastSize.height {
            CardLog.write("frame size \(lastSize.width)x\(lastSize.height) -> \(w)x\(h)")
            lastSize = (w, h)
        }
        // A gap means the card itself stopped sending (HDMI dropout, USB stall): the
        // stream freezes on the phone even though the network is fine.
        let now = CFAbsoluteTimeGetCurrent()
        if lastFrameAt > 0, now - lastFrameAt > 0.3 {
            CardLog.write("card gap: no frames for \(Int((now - lastFrameAt) * 1000)) ms")
        }
        lastFrameAt = now
        framesSinceLog += 1
        logStatsIfDue()
        let stamp = CMTimeConvertScale(sampleBuffer.presentationTimeStamp, timescale: 1_000_000_000, method: .default)
        let handler = handlerLock.withLock { frameHandler }
        handler?(image, stamp.value)
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        dropsSinceLog += 1
        logStatsIfDue()
    }

    /// One line a minute while running, plus at once if frames stop or many drop.
    private func logStatsIfDue() {
        let elapsed = Date().timeIntervalSince(lastStatsAt)
        guard elapsed >= 60 || dropsSinceLog >= 30 else { return }
        let fps = elapsed > 0 ? Double(framesSinceLog) / elapsed : 0
        CardLog.write("stats: \(framesSinceLog) frames (\(String(format: "%.1f", fps)) fps), \(dropsSinceLog) dropped in \(Int(elapsed)) s")
        framesSinceLog = 0
        dropsSinceLog = 0
        lastStatsAt = Date()
    }

    static func ensureCameraAccess() async throws {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            return
        case .notDetermined:
            if await AVCaptureDevice.requestAccess(for: .video) { return }
        default:
            break
        }
        CardLog.write("camera access is off")
        throw MediaError("Camera access is off for TailRemote (needed for the capture card). Turn it on in System Settings → Privacy & Security → Camera.")
    }
}

// MARK: - Capture-card sound

/// Sound from the capture card's HDMI audio, in place of ScreenCaptureKit system audio
/// (which needs a display stream and so trips screen-capture detection).
/// Hands out 48 kHz stereo Int16 PCM, the same thing the system-audio path pushes.
final class CaptureCardAudio: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let session = AVCaptureSession()
    private let output = AVCaptureAudioDataOutput()
    private let queue = DispatchQueue(label: "TailRemote.capturecard.audio", qos: .userInitiated)
    private let onPCM: (UnsafeBufferPointer<Int16>) -> Void
    private var scratch = [Int16](repeating: 0, count: 4096)

    init(deviceName: String, onPCM: @escaping (UnsafeBufferPointer<Int16>) -> Void) throws {
        self.onPCM = onPCM
        super.init()
        let types: [AVCaptureDevice.DeviceType]
        if #available(macOS 14.0, *) {
            types = [.microphone, .external]
        } else {
            types = [.builtInMicrophone, .externalUnknown]
        }
        let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .audio, position: .unspecified)
        guard let device = discovery.devices.first(where: {
            $0.localizedName.localizedCaseInsensitiveContains(deviceName)
        }) else {
            throw MediaError("Capture card sound '\(deviceName)' not found.")
        }
        let input = try AVCaptureDeviceInput(device: device)
        session.beginConfiguration()
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            throw MediaError("Capture card sound is busy.")
        }
        session.addInput(input)
        // Ask AVFoundation to convert to what the Opus encoder wants.
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            throw MediaError("Capture card sound can't be read.")
        }
        session.addOutput(output)
        session.commitConfiguration()
        NSLog("Capture card: sound from '%@'", device.localizedName)
    }

    func start() { queue.async { self.session.startRunning() } }
    func stop() { queue.async { self.session.stopRunning() } }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard sampleBuffer.isValid, sampleBuffer.numSamples > 0,
              let asbd = sampleBuffer.formatDescription?.audioStreamBasicDescription,
              asbd.mFormatID == kAudioFormatLinearPCM, asbd.mBitsPerChannel == 16,
              asbd.mChannelsPerFrame == 2 else { return }
        let count = sampleBuffer.numSamples * 2
        if scratch.count < count { scratch = [Int16](repeating: 0, count: count) }
        try? sampleBuffer.withAudioBufferList { buffers, _ in
            guard let first = buffers.first, let data = first.mData else { return }
            let available = Int(first.mDataByteSize) / MemoryLayout<Int16>.size
            let n = min(count, available)
            scratch.withUnsafeMutableBufferPointer { dst in
                dst.baseAddress?.update(from: data.assumingMemoryBound(to: Int16.self), count: n)
            }
            scratch.withUnsafeBufferPointer { buf in
                onPCM(UnsafeBufferPointer(start: buf.baseAddress, count: n))
            }
        }
    }

    static func ensureMicrophoneAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    /// One per audio session, keyed by the session object (extensions can't add stored properties).
    nonisolated(unsafe) static var active: [ObjectIdentifier: CaptureCardAudio] = [:]
    static let activeLock = NSLock()
}

/// Pick the card's 1920x1080 420v format and fix it at 60 fps. Left alone, macOS can
/// run the card well below 60, which makes the stream look choppy.
func lockCaptureCardTo1080p60(_ device: AVCaptureDevice) -> String {
    let wanted = device.formats.filter { f in
        let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
        return d.width == 1920 && d.height == 1080
            && CMFormatDescriptionGetMediaSubType(f.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            && f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 59.9 }
    }
    guard let format = wanted.first,
          let range = format.videoSupportedFrameRateRanges.first(where: { $0.maxFrameRate >= 59.9 }) else {
        return "no 1080p60 format; left as is"
    }
    do {
        try device.lockForConfiguration()
        device.activeFormat = format
        device.activeVideoMinFrameDuration = range.minFrameDuration
        device.activeVideoMaxFrameDuration = range.minFrameDuration
        device.unlockForConfiguration()
        return "locked 1920x1080 @ \(Int(range.maxFrameRate.rounded())) fps"
    } catch {
        return "could not lock format: \(error.localizedDescription)"
    }
}
