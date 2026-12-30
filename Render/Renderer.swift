import CoreImage
import CoreVideo
import Metal
import MetalKit
import simd

struct TiltParams {
    var focusY: Float = 0.5
    var band: Float = 0.12
    var feather: Float = 0.22
    var blur: Float = 22            // slider value, defined at 1280px
    var saturation: Float = 1.5
    var contrast: Float = 1.12
    var vignette: Float = 0.25
    var angle: Float = 0
}

/// Matches `Uniforms` in TiltShift.metal (all 4-byte floats, float2 last and 8-byte aligned).
private struct GPUUniforms {
    var focusY, band, feather, maxBlur, saturation, contrast, vignette, angle, aspect: Float
    var pad: Float = 0
    var texel: SIMD2<Float>
}

/// Draws camera frames through the tilt-shift shader, to the screen or to a pixel buffer. No CPU copies.
final class Renderer: NSObject, MTKViewDelegate {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private var cache: CVMetalTextureCache!
    private let lock = NSLock()
    private var _params = TiltParams()
    private var latest: CVPixelBuffer?

    var params: TiltParams {
        get { lock.lock(); defer { lock.unlock() }; return _params }
        set { lock.lock(); _params = newValue; lock.unlock() }
    }

    override init() {
        device = MTLCreateSystemDefaultDevice()!
        queue = device.makeCommandQueue()!
        let lib = device.makeDefaultLibrary()!
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = lib.makeFunction(name: "tsVertex")
        d.fragmentFunction = lib.makeFunction(name: "tsFragment")
        d.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipeline = try! device.makeRenderPipelineState(descriptor: d)
        super.init()
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
    }

    func makeView() -> MTKView {
        let v = MTKView(frame: .zero, device: device)
        v.delegate = self
        v.framebufferOnly = true
        v.colorPixelFormat = .bgra8Unorm
        v.preferredFramesPerSecond = 30
        return v
    }

    func show(_ pb: CVPixelBuffer) { lock.lock(); latest = pb; lock.unlock() }

    private func texture(_ pb: CVPixelBuffer) -> MTLTexture? {
        var t: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .bgra8Unorm,
                                                  CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb), 0, &t)
        return t.flatMap(CVMetalTextureGetTexture)
    }

    private func encode(source: MTLTexture, target: MTLTexture, params p: TiltParams, cb: MTLCommandBuffer) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { return }
        var u = GPUUniforms(focusY: p.focusY, band: p.band, feather: p.feather,
                            maxBlur: BlurMath.scaledMaxBlur(slider: p.blur, width: source.width, height: source.height),
                            saturation: p.saturation, contrast: p.contrast, vignette: p.vignette, angle: p.angle,
                            aspect: Float(source.width) / Float(source.height),
                            texel: SIMD2(1 / Float(source.width), 1 / Float(source.height)))
        enc.setRenderPipelineState(pipeline)
        enc.setFragmentTexture(source, index: 0)
        enc.setFragmentBytes(&u, length: MemoryLayout<GPUUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    /// Render one frame into `output` (must be BGRA, IOSurface/Metal compatible) and wait for the GPU.
    func render(_ input: CVPixelBuffer, into output: CVPixelBuffer) {
        guard let src = texture(input), let dst = texture(output), let cb = queue.makeCommandBuffer() else { return }
        encode(source: src, target: dst, params: params, cb: cb)
        cb.commit()
        cb.waitUntilCompleted()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
    func draw(in view: MTKView) {
        lock.lock(); let pb = latest; lock.unlock()
        guard let pb, let src = texture(pb), let drawable = view.currentDrawable, let cb = queue.makeCommandBuffer() else { return }
        encode(source: src, target: drawable.texture, params: params, cb: cb)
        cb.present(drawable)
        cb.commit()
    }

    static func makeBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, [
            kCVPixelBufferIOSurfacePropertiesKey: [:],
            kCVPixelBufferMetalCompatibilityKey: true,
        ] as CFDictionary, &pb)
        return pb
    }
}
