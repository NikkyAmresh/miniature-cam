import AVFoundation
import Foundation

struct Lens: Identifiable, Hashable {
    let id: String
    let label: String
    let type: AVCaptureDevice.DeviceType
    let position: AVCaptureDevice.Position
}

enum VideoMode: String, CaseIterable, Identifiable {
    case uhd30 = "4K 30", hd60 = "1080p 60"
    var id: String { rawValue }
    var size: (w: Int32, h: Int32) { self == .uhd30 ? (3840, 2160) : (1920, 1080) }
    var fps: Double { self == .uhd30 ? 30 : 60 }
}

/// Owns the AVCaptureSession and hands raw BGRA frames (and mic audio) to its callbacks on `queue`.
final class CameraService: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    @Published private(set) var lenses: [Lens] = []
    @Published private(set) var lens: Lens?
    @Published private(set) var mode: VideoMode = .uhd30
    @Published private(set) var focusLocked = false
    @Published private(set) var denied = false

    var onFrame: ((CVPixelBuffer, CMTime) -> Void)?
    var onAudio: ((CMSampleBuffer) -> Void)?

    let queue = DispatchQueue(label: "camera.frames", qos: .userInitiated)
    private let session = AVCaptureSession()
    private let videoOut = AVCaptureVideoDataOutput()
    private let audioOut = AVCaptureAudioDataOutput()
    private var device: AVCaptureDevice?
    private var outputsAdded = false

    func start() {
        Task {
            guard await AVCaptureDevice.requestAccess(for: .video) else { await MainActor.run { denied = true }; return }
            _ = await AVCaptureDevice.requestAccess(for: .audio)
            let found = discover()
            await MainActor.run {
                lenses = found
                if let first = found.first(where: { $0.id == "wide" }) ?? found.first { select(first) }
            }
        }
    }

    func stop() { queue.async { self.session.stopRunning() } }

    private func discover() -> [Lens] {
        func has(_ t: AVCaptureDevice.DeviceType, _ p: AVCaptureDevice.Position) -> Bool {
            AVCaptureDevice.default(t, for: .video, position: p) != nil
        }
        var out: [Lens] = []
        if has(.builtInUltraWideCamera, .back) { out.append(Lens(id: "ultra", label: "0.5x", type: .builtInUltraWideCamera, position: .back)) }
        if has(.builtInWideAngleCamera, .back) { out.append(Lens(id: "wide", label: "1x", type: .builtInWideAngleCamera, position: .back)) }
        if let tele = AVCaptureDevice.default(.builtInTelephotoCamera, for: .video, position: .back) {
            var label = "Tele"
            if let wide = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) {
                // zoom factor ≈ ratio of the tangents of half the fields of view
                let ratio = tan(Double(wide.activeFormat.videoFieldOfView) * .pi / 360) / tan(Double(tele.activeFormat.videoFieldOfView) * .pi / 360)
                let x = (ratio * 2).rounded() / 2
                label = x == x.rounded() ? "\(Int(x))x" : "\(x)x"
            }
            out.append(Lens(id: "tele", label: label, type: .builtInTelephotoCamera, position: .back))
        }
        if has(.builtInWideAngleCamera, .front) { out.append(Lens(id: "front", label: "Selfie", type: .builtInWideAngleCamera, position: .front)) }
        return out
    }

    func select(_ l: Lens) { lens = l; configure() }
    func setMode(_ m: VideoMode) { mode = m; configure() }

    private func configure() {
        guard let l = lens else { return }
        let mode = self.mode
        queue.async { [self] in
            guard let dev = AVCaptureDevice.default(l.type, for: .video, position: l.position),
                  let input = try? AVCaptureDeviceInput(device: dev) else { return }
            session.beginConfiguration()
            session.inputs.forEach { session.removeInput($0) }
            if session.canAddInput(input) { session.addInput(input) }
            if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
               let mic = AVCaptureDevice.default(for: .audio), let mi = try? AVCaptureDeviceInput(device: mic), session.canAddInput(mi) {
                session.addInput(mi)
            }
            if !outputsAdded {
                videoOut.alwaysDiscardsLateVideoFrames = true
                videoOut.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
                videoOut.setSampleBufferDelegate(self, queue: queue)
                if session.canAddOutput(videoOut) { session.addOutput(videoOut) }
                audioOut.setSampleBufferDelegate(self, queue: queue)
                if session.canAddOutput(audioOut) { session.addOutput(audioOut) }
                outputsAdded = true
            }
            session.commitConfiguration()

            applyFormat(dev, mode)

            if let c = videoOut.connection(with: .video) {
                if c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
                if c.isVideoMirroringSupported { c.isVideoMirrored = l.position == .front }
                if c.isVideoStabilizationSupported {
                    c.preferredVideoStabilizationMode = dev.activeFormat.isVideoStabilizationModeSupported(.cinematicExtended) ? .cinematicExtended : .cinematic
                }
            }
            device = dev
            if !session.isRunning { session.startRunning() }
            DispatchQueue.main.async { self.focusLocked = false }
        }
    }

    private func applyFormat(_ dev: AVCaptureDevice, _ mode: VideoMode) {
        let wanted = dev.formats.filter {
            let d = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
            return d.width == mode.size.w && d.height == mode.size.h
                && $0.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= mode.fps }
        }
        let pick = wanted.first { $0.isVideoStabilizationModeSupported(.cinematicExtended) } ?? wanted.first
        guard let pick, (try? dev.lockForConfiguration()) != nil else { return }
        dev.activeFormat = pick
        let dur = CMTime(value: 1, timescale: CMTimeScale(mode.fps))
        dev.activeVideoMinFrameDuration = dur
        dev.activeVideoMaxFrameDuration = dur
        dev.unlockForConfiguration()
    }

    // MARK: focus

    /// `point` is normalised preview space (0...1, origin top-left, portrait).
    func focus(at point: CGPoint) {
        guard let dev = device, let l = lens else { return }
        // sensor is landscape; portrait is rotated 90°, front camera is mirrored
        let poi = l.position == .front ? CGPoint(x: point.y, y: point.x) : CGPoint(x: point.y, y: 1 - point.x)
        queue.async {
            guard (try? dev.lockForConfiguration()) != nil else { return }
            if dev.isFocusPointOfInterestSupported { dev.focusPointOfInterest = poi; dev.focusMode = .autoFocus }
            if dev.isExposurePointOfInterestSupported { dev.exposurePointOfInterest = poi; dev.exposureMode = .autoExpose }
            dev.unlockForConfiguration()
            DispatchQueue.main.async { self.focusLocked = false }
        }
    }

    func toggleLock() {
        guard let dev = device else { return }
        let lock = !focusLocked
        queue.async {
            guard (try? dev.lockForConfiguration()) != nil else { return }
            if lock {
                if dev.isFocusModeSupported(.locked) { dev.focusMode = .locked }
                if dev.isExposureModeSupported(.locked) { dev.exposureMode = .locked }
            } else {
                if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
                if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
            }
            dev.unlockForConfiguration()
            DispatchQueue.main.async { self.focusLocked = lock }
        }
    }

    // MARK: delegates

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === audioOut { onAudio?(sb); return }
        guard let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        onFrame?(pb, CMSampleBufferGetPresentationTimeStamp(sb))
    }
}
