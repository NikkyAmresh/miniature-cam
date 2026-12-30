import AVFoundation
import Foundation

struct Lens: Identifiable, Hashable {
    let id: String
    let label: String
    let type: AVCaptureDevice.DeviceType
    let position: AVCaptureDevice.Position
    var depth: DepthKind = .none
}

enum VideoMode: String, CaseIterable, Identifiable {
    case uhd30 = "4K 30", hd60 = "1080p 60"
    var id: String { rawValue }
    var size: (w: Int32, h: Int32) { self == .uhd30 ? (3840, 2160) : (1920, 1080) }
    var fps: Double { self == .uhd30 ? 30 : 60 }
}

/// Owns the AVCaptureSession and hands raw BGRA frames (and mic audio) to its callbacks on `queue`.
final class CameraService: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate, AVCaptureDataOutputSynchronizerDelegate {
    @Published private(set) var lenses: [Lens] = []
    @Published private(set) var lens: Lens?
    /// Use AI depth even when the lens has LiDAR or dual-camera depth.
    @Published var preferAI = UserDefaults.standard.bool(forKey: "preferAIDepth") {
        didSet { UserDefaults.standard.set(preferAI, forKey: "preferAIDepth"); if oldValue != preferAI { configure() } }
    }
    var hasHardwareDepth: Bool { lens?.depth == .lidar || lens?.depth == .dual }
    @Published private(set) var mode: VideoMode = .uhd30
    @Published private(set) var focusLocked = false
    @Published private(set) var denied = false

    var onFrame: ((CVPixelBuffer, CMTime, CVPixelBuffer?) -> Void)?
    /// Current depth source; replaced on `queue` when the lens changes.
    private(set) var depth: DepthProvider = NoDepth()
    @Published private(set) var depthKind: DepthKind = .none
    var onAudio: ((CMSampleBuffer) -> Void)?

    let queue = DispatchQueue(label: "camera.frames", qos: .userInitiated)
    private let session = AVCaptureSession()
    private let videoOut = AVCaptureVideoDataOutput()
    private let audioOut = AVCaptureAudioDataOutput()
    private let depthOut = AVCaptureDepthDataOutput()
    private var ml: MLDepth?
    @Published private(set) var aiPending = false
    private var sync: AVCaptureDataOutputSynchronizer?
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
        if has(.builtInWideAngleCamera, .back) {
            // the 1x lens runs on the depth-capable virtual device when the phone has one
            let best = DepthSelector.best()
            out.append(Lens(id: "wide", label: "1x", type: best?.type ?? .builtInWideAngleCamera, position: .back, depth: best?.kind ?? .none))
        }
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
        // no hardware depth on this lens: AI depth, which may still need its model downloaded
        for i in out.indices where out[i].depth == .none { out[i].depth = .ai }
        return out
    }

    func select(_ l: Lens) { lens = l; configure() }
    func resume() { configure() }
    func setMode(_ m: VideoMode) { mode = m; configure() }

    private func configure() {
        guard var l = lens else { return }
        if preferAI, l.depth == .lidar || l.depth == .dual { l.depth = .ai }   // user chose AI over the hardware sensor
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
            let wantDepth = l.depth == .lidar || l.depth == .dual
            if wantDepth {
                depthOut.isFilteringEnabled = true
                depthOut.alwaysDiscardsLateDepthData = true
                if !session.outputs.contains(depthOut), session.canAddOutput(depthOut) { session.addOutput(depthOut) }
            } else if session.outputs.contains(depthOut) {
                session.removeOutput(depthOut)
            }
            session.commitConfiguration()

            applyFormat(dev, mode, depth: wantDepth)
            sync = nil
            videoOut.setSampleBufferDelegate(self, queue: queue)
            let hasDepth = wantDepth && session.outputs.contains(depthOut)
            if !MLDepth.isAvailable { ml = nil } else if ml == nil, l.depth == .ai { ml = MLDepth() }
            if hasDepth {
                depth = DepthSelector.provider(for: l.depth)
            } else if l.depth == .ai, let model = ml {
                depth = model
            } else {
                depth = NoDepth()
            }

            if let c = videoOut.connection(with: .video) {
                if c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
                if c.isVideoMirroringSupported { c.isVideoMirrored = l.position == .front }
                if c.isVideoStabilizationSupported {
                    c.preferredVideoStabilizationMode = dev.activeFormat.isVideoStabilizationModeSupported(.cinematicExtended) ? .cinematicExtended : .cinematic
                }
            }
            if hasDepth, let dc = depthOut.connection(with: .depthData) {
                if dc.isVideoRotationAngleSupported(90) { dc.videoRotationAngle = 90 }
                if dc.isVideoMirroringSupported { dc.isVideoMirrored = l.position == .front }
                let s = AVCaptureDataOutputSynchronizer(dataOutputs: [videoOut, depthOut])
                s.setDelegate(self, queue: queue)
                sync = s
            }
            device = dev
            let kind = depth.kind
            let pending = l.depth == .ai && ml == nil
            DispatchQueue.main.async { self.depthKind = kind; self.aiPending = pending }
            if !session.isRunning { session.startRunning() }
            DispatchQueue.main.async { self.focusLocked = false }
        }
    }

    private func applyFormat(_ dev: AVCaptureDevice, _ mode: VideoMode, depth: Bool) {
        func dims(_ f: AVCaptureDevice.Format) -> CMVideoDimensions { CMVideoFormatDescriptionGetDimensions(f.formatDescription) }
        func fpsOK(_ f: AVCaptureDevice.Format, _ fps: Double) -> Bool { f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= fps } }
        func bestDepthFormat(_ f: AVCaptureDevice.Format) -> AVCaptureDevice.Format? {
            let v = dims(f)
            let aspect = Double(v.width) / Double(v.height)
            return f.supportedDepthDataFormats
                .filter { let d = CMVideoFormatDescriptionGetDimensions($0.formatDescription); return abs(Double(d.width) / Double(d.height) - aspect) < 0.02 }
                .max { CMVideoFormatDescriptionGetDimensions($0.formatDescription).width < CMVideoFormatDescriptionGetDimensions($1.formatDescription).width }
        }
        let wanted = dev.formats.filter { dims($0).width == mode.size.w && dims($0).height == mode.size.h && fpsOK($0, mode.fps) }
        var pick: AVCaptureDevice.Format?
        var depthFormat: AVCaptureDevice.Format?
        if depth {
            // depth needs a format that also offers a depth map with the same aspect; fall back to the biggest one that does
            let ok = dev.formats.filter { bestDepthFormat($0) != nil && fpsOK($0, min(mode.fps, 30)) }
            pick = wanted.first { bestDepthFormat($0) != nil } ?? ok.filter { dims($0).width <= mode.size.w }.max { dims($0).width < dims($1).width } ?? wanted.first
            depthFormat = pick.flatMap(bestDepthFormat)
        } else {
            pick = wanted.first { $0.isVideoStabilizationModeSupported(.cinematicExtended) } ?? wanted.first
        }
        guard let pick, (try? dev.lockForConfiguration()) != nil else { return }
        dev.activeFormat = pick
        if let depthFormat { dev.activeDepthDataFormat = depthFormat }
        let fps = fpsOK(pick, mode.fps) ? mode.fps : 30
        let dur = CMTime(value: 1, timescale: CMTimeScale(fps))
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
        onFrame?(pb, CMSampleBufferGetPresentationTimeStamp(sb), nil)
    }

    func dataOutputSynchronizer(_ synchronizer: AVCaptureDataOutputSynchronizer, didOutput collection: AVCaptureSynchronizedDataCollection) {
        guard let v = collection.synchronizedData(for: videoOut) as? AVCaptureSynchronizedSampleBufferData, !v.sampleBufferWasDropped,
              let pb = CMSampleBufferGetImageBuffer(v.sampleBuffer) else { return }
        var map: CVPixelBuffer?
        if let d = collection.synchronizedData(for: depthOut) as? AVCaptureSynchronizedDepthData, !d.depthDataWasDropped {
            map = d.depthData.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32).depthDataMap
        }
        onFrame?(pb, CMSampleBufferGetPresentationTimeStamp(v.sampleBuffer), map)
    }
}
