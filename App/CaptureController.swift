import AVFoundation
import SwiftUI

/// Glues camera → renderer → recorder / photo, and holds UI state.
final class CaptureController: ObservableObject {
    let camera = CameraService()
    let renderer = Renderer()

    @Published var params = TiltParams() { didSet { renderer.params = params } }
    @Published var speed = 4
    @Published private(set) var recording = false
    @Published private(set) var outputSeconds: Double = 0
    @Published private(set) var busy = false
    @Published private(set) var message: String?

    private let lock = NSLock()
    private var recorder: Recorder?
    private var photoRequested = false
    private var pendingStart: (speed: Int, audio: Bool)?

    init() {
        camera.onFrame = { [weak self] pb, t in self?.handle(pb, t) }
        camera.onAudio = { [weak self] sb in
            guard let self else { return }
            self.lock.lock(); let r = self.recorder; self.lock.unlock()
            r?.appendAudio(sb)
        }
    }

    private func handle(_ pb: CVPixelBuffer, _ time: CMTime) {
        renderer.show(pb)
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        lock.lock()
        let wantPhoto = photoRequested
        photoRequested = false
        if recorder == nil, let p = pendingStart {
            pendingStart = nil
            recorder = try? Recorder(width: w, height: h, speed: p.speed, withAudio: p.audio)
            if recorder == nil { DispatchQueue.main.async { self.recording = false; self.flash("Could not start recording") } }
        }
        let rec = recorder
        lock.unlock()

        if wantPhoto, let out = Renderer.makeBuffer(width: w, height: h) {
            renderer.render(pb, into: out)
            Task {
                do { try await save { try await PhotoLibrary.savePhoto(out) }; flash("Photo saved") }
                catch { flash("Save failed") }
            }
        }
        if let rec, rec.wantsFrame(), let pool = rec.pool {
            var out: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
            if let out {
                renderer.render(pb, into: out)
                rec.append(out, cameraTime: time)
                let secs = Double(rec.written) / Double(SpeedMath.outputFPS)
                DispatchQueue.main.async { self.outputSeconds = secs }
            }
        }
    }

    func takePhoto() {
        lock.lock(); photoRequested = true; lock.unlock()
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    func toggleRecord() {
        if recording {
            lock.lock(); let r = recorder; recorder = nil; pendingStart = nil; lock.unlock()
            recording = false
            guard let r else { return }
            busy = true
            Task {
                let url = await r.finish()
                await MainActor.run { busy = false }
                guard let url else { flash("Too short: record a bit longer at this speed"); return }
                do { try await save { try await PhotoLibrary.saveVideo(url) }; flash("\(r.speed)x video saved") }
                catch { flash("Save failed") }
            }
        } else {
            outputSeconds = 0
            lock.lock(); pendingStart = (speed, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized); lock.unlock()
            recording = true
        }
    }

    private func save(_ work: () async throws -> Void) async throws {
        guard await PhotoLibrary.authorized() else { flash("Allow Photos access in Settings"); throw CancellationError() }
        try await work()
    }

    func flash(_ text: String) {
        DispatchQueue.main.async {
            self.message = text
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if self.message == text { self.message = nil } }
        }
    }
}
