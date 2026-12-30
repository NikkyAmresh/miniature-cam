import AVFoundation
import CoreVideo
import Metal

enum DepthKind {
    case lidar, dual, ai, none
    var badge: String {
        switch self {
        case .lidar: return "LiDAR"
        case .dual: return "Dual"
        case .ai: return "AI"
        case .none: return "Band"
        }
    }
}

/// Supplies a per-frame depth texture (R32Float, metres) aligned with the camera frame, or nil for band-only blur.
protocol DepthProvider: AnyObject {
    var kind: DepthKind { get }
    /// Most recent depth map, for CPU lookups such as tap-to-focus.
    var latestMap: CVPixelBuffer? { get }
    func depth(for frame: CVPixelBuffer, time: CMTime) -> MTLTexture?
}

final class NoDepth: DepthProvider {
    let kind = DepthKind.none
    let latestMap: CVPixelBuffer? = nil
    func depth(for frame: CVPixelBuffer, time: CMTime) -> MTLTexture? { nil }
}

/// Depth delivered by AVCaptureDepthDataOutput, synchronised with the video frame by CameraService.
class SyncedDepth: DepthProvider {
    let kind: DepthKind
    private let lock = NSLock()
    private var map: CVPixelBuffer?
    private var cvTexture: CVMetalTexture?
    private var cache: CVMetalTextureCache?

    init(kind: DepthKind) {
        self.kind = kind
        if let dev = MTLCreateSystemDefaultDevice() { CVMetalTextureCacheCreate(nil, nil, dev, nil, &cache) }
    }

    var latestMap: CVPixelBuffer? { lock.lock(); defer { lock.unlock() }; return map }

    /// `m` must be kCVPixelFormatType_DepthFloat32 (convert first).
    func ingest(_ m: CVPixelBuffer?) {
        guard let m, let cache else { return }
        var t: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, m, nil, .r32Float,
                                                  CVPixelBufferGetWidth(m), CVPixelBufferGetHeight(m), 0, &t)
        lock.lock(); map = m; cvTexture = t; lock.unlock()
    }

    func depth(for frame: CVPixelBuffer, time: CMTime) -> MTLTexture? {
        lock.lock(); defer { lock.unlock() }
        return cvTexture.flatMap(CVMetalTextureGetTexture)
    }
}

final class LiDARDepth: SyncedDepth {
    static let deviceType = AVCaptureDevice.DeviceType.builtInLiDARDepthCamera
    init() { super.init(kind: .lidar) }
}

final class DualCameraDepth: SyncedDepth {
    static let deviceTypes: [AVCaptureDevice.DeviceType] = [.builtInDualWideCamera, .builtInDualCamera]
    init() { super.init(kind: .dual) }
}

enum DepthSelector {
    /// Best hardware depth source on the back camera: LiDAR, then dual-wide, then dual. nil = band only.
    static func best() -> (kind: DepthKind, type: AVCaptureDevice.DeviceType)? {
        if AVCaptureDevice.default(LiDARDepth.deviceType, for: .video, position: .back) != nil { return (.lidar, LiDARDepth.deviceType) }
        for t in DualCameraDepth.deviceTypes where AVCaptureDevice.default(t, for: .video, position: .back) != nil { return (.dual, t) }
        return nil
    }

    static func provider(for kind: DepthKind) -> DepthProvider {
        switch kind {
        case .lidar: return LiDARDepth()
        case .dual: return DualCameraDepth()
        default: return NoDepth()
        }
    }
}

extension DepthProvider {
    /// Depth in metres at a normalised point (0...1, origin top-left), or nil when missing/invalid.
    func value(atNormalized p: CGPoint) -> Float? {
        guard let m = latestMap else { return nil }
        CVPixelBufferLockBaseAddress(m, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(m, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(m) else { return nil }
        let w = CVPixelBufferGetWidth(m), h = CVPixelBufferGetHeight(m)
        let x = min(w - 1, max(0, Int(p.x * CGFloat(w)))), y = min(h - 1, max(0, Int(p.y * CGFloat(h))))
        let v = base.advanced(by: y * CVPixelBufferGetBytesPerRow(m)).assumingMemoryBound(to: Float32.self)[x]
        return v.isFinite && v > 0.05 ? v : nil
    }
}
