import CoreML
import CoreVideo
import Metal
import Vision

/// Monocular depth from Apple's Core ML Depth Anything V2 Small. Runs on the Neural Engine every few frames
/// and reuses the last map in between. Output is mapped to pseudo-metres (see DepthMath).
final class MLDepth: DepthProvider {
    static let modelName = "DepthAnythingV2SmallF16"
    static var modelURL: URL? { Bundle.main.url(forResource: modelName, withExtension: "mlmodelc") }
    static var isAvailable: Bool { modelURL != nil }
    /// Run inference on every Nth live frame.
    static let liveStride = 3

    let kind = DepthKind.ai
    private let model: VNCoreMLModel
    private let work = DispatchQueue(label: "mldepth", qos: .userInitiated)
    private let lock = NSLock()
    private var cache: CVMetalTextureCache?
    private var map: CVPixelBuffer?
    private var cvTexture: CVMetalTexture?
    private var frameCount = 0
    private var busy = false
    private var range: (lo: Float, hi: Float)?

    init?() {
        guard let url = Self.modelURL else { return nil }
        let cfg = MLModelConfiguration()
        cfg.computeUnits = .all
        guard let ml = try? MLModel(contentsOf: url, configuration: cfg), let vn = try? VNCoreMLModel(for: ml),
              let dev = MTLCreateSystemDefaultDevice() else { return nil }
        model = vn
        CVMetalTextureCacheCreate(nil, nil, dev, nil, &cache)
    }

    var latestMap: CVPixelBuffer? { lock.lock(); defer { lock.unlock() }; return map }

    func depth(for frame: CVPixelBuffer, time: CMTime) -> MTLTexture? {
        lock.lock()
        frameCount += 1
        let start = (frameCount - 1) % Self.liveStride == 0 && !busy
        if start { busy = true }
        let tex = cvTexture.flatMap(CVMetalTextureGetTexture)
        lock.unlock()
        if start { work.async { self.run(frame) } }
        return tex
    }

    /// Blocking inference for offline editing. `reuse` returns the previous map without running the model.
    func depthSync(for frame: CVPixelBuffer, reuse: Bool = false) -> MTLTexture? {
        if !reuse { work.sync { run(frame) } }
        lock.lock(); defer { lock.unlock() }
        return cvTexture.flatMap(CVMetalTextureGetTexture)
    }

    private func run(_ frame: CVPixelBuffer) {
        defer { lock.lock(); busy = false; lock.unlock() }
        let req = VNCoreMLRequest(model: model)
        req.imageCropAndScaleOption = .scaleFill     // whole frame is squeezed to the model size, so uv maps 1:1
        guard (try? VNImageRequestHandler(cvPixelBuffer: frame, options: [:]).perform([req])) != nil,
              let (raw, w, h) = Self.floats(from: req.results?.first), raw.count == w * h, w > 1, h > 1 else { return }

        let lo = raw.min()!, hi = raw.max()!
        let r = DepthMath.smoothRange(previous: range, lo: lo, hi: hi)
        range = r

        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_DepthFloat32,
                            [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
        guard let pb, let cache else { return }
        CVPixelBufferLockBaseAddress(pb, [])
        if let base = CVPixelBufferGetBaseAddress(pb) {
            let stride = CVPixelBufferGetBytesPerRow(pb) / MemoryLayout<Float32>.size
            let dst = base.assumingMemoryBound(to: Float32.self)
            for y in 0..<h { for x in 0..<w { dst[y * stride + x] = DepthMath.pseudoDepth(raw: raw[y * w + x], lo: r.lo, hi: r.hi) } }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        var t: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .r32Float, w, h, 0, &t)
        lock.lock(); map = pb; cvTexture = t; lock.unlock()
    }

    // MARK: output decoding (the model may expose an image or a multi-array depending on conversion)

    private static func floats(from obs: VNObservation?) -> ([Float], Int, Int)? {
        if let o = obs as? VNPixelBufferObservation { return read(o.pixelBuffer) }
        if let o = obs as? VNCoreMLFeatureValueObservation {
            if let pb = o.featureValue.imageBufferValue { return read(pb) }
            if let a = o.featureValue.multiArrayValue { return read(a) }
        }
        return nil
    }

    private static func read(_ pb: CVPixelBuffer) -> ([Float], Int, Int)? {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), bpr = CVPixelBufferGetBytesPerRow(pb)
        var out = [Float](repeating: 0, count: w * h)
        switch CVPixelBufferGetPixelFormatType(pb) {
        case kCVPixelFormatType_OneComponent8:
            for y in 0..<h { let row = base.advanced(by: y * bpr).assumingMemoryBound(to: UInt8.self); for x in 0..<w { out[y * w + x] = Float(row[x]) } }
        case kCVPixelFormatType_OneComponent32Float, kCVPixelFormatType_DepthFloat32, kCVPixelFormatType_DisparityFloat32:
            for y in 0..<h { let row = base.advanced(by: y * bpr).assumingMemoryBound(to: Float32.self); for x in 0..<w { out[y * w + x] = row[x] } }
        #if arch(arm64)
        case kCVPixelFormatType_OneComponent16Half, kCVPixelFormatType_DepthFloat16, kCVPixelFormatType_DisparityFloat16:
            for y in 0..<h { let row = base.advanced(by: y * bpr).assumingMemoryBound(to: Float16.self); for x in 0..<w { out[y * w + x] = Float(row[x]) } }
        #endif
        default: return nil
        }
        return (out, w, h)
    }

    private static func read(_ a: MLMultiArray) -> ([Float], Int, Int)? {
        let dims = a.shape.map(\.intValue)
        guard dims.count >= 2 else { return nil }
        let h = dims[dims.count - 2], w = dims[dims.count - 1]
        let s = a.strides.map(\.intValue)
        let sy = s[s.count - 2], sx = s[s.count - 1]
        var out = [Float](repeating: 0, count: w * h)
        switch a.dataType {
        case .float32:
            let p = a.dataPointer.assumingMemoryBound(to: Float32.self)
            for y in 0..<h { for x in 0..<w { out[y * w + x] = p[y * sy + x * sx] } }
        #if arch(arm64)
        case .float16:
            let p = a.dataPointer.assumingMemoryBound(to: Float16.self)
            for y in 0..<h { for x in 0..<w { out[y * w + x] = Float(p[y * sy + x * sx]) } }
        #endif
        default: return nil
        }
        return (out, w, h)
    }
}
