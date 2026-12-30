import CoreGraphics

/// Pure helpers mirrored by TiltShift.metal, kept here so they can be unit tested.
enum BlurMath {
    static func smoothstep(_ e0: Float, _ e1: Float, _ x: Float) -> Float {
        guard e1 > e0 else { return x < e0 ? 0 : 1 }
        let t = min(1, max(0, (x - e0) / (e1 - e0)))
        return t * t * (3 - 2 * t)
    }

    /// Blur radius in pixels at distance `d` (fraction of image height) from the focus line.
    static func bandRadius(distance d: Float, band: Float, feather: Float, maxBlur: Float) -> Float {
        smoothstep(band, band + feather, abs(d)) * maxBlur
    }

    /// Distance from the focus line for point `uv` (0...1, y down), for a band tilted by `angle` radians.
    static func bandDistance(uv: CGPoint, focusY: Float, angle: Float, aspect: Float) -> Float {
        let px = (Float(uv.x) - 0.5) * aspect
        let py = Float(uv.y) - focusY
        return -px * sin(angle) + py * cos(angle)
    }

    /// Depth mode: blur grows with distance (metres) from the focus depth, saturating at `range`.
    static func depthRadius(depth: Float, focusDepth: Float, range: Float, maxBlur: Float) -> Float {
        guard depth.isFinite, depth > 0.05 else { return 0 }
        return min(1, max(0, abs(depth - focusDepth) / max(range, 0.01))) * maxBlur
    }

    /// Hybrid: the larger of band and depth blur, scaled 0.5...1 by the mix slider (0...1).
    static func hybridRadius(band: Float, depth: Float, mix: Float) -> Float {
        max(band, depth) * (0.5 + 0.5 * min(1, max(0, mix)))
    }

    /// The slider's blur value is defined at 1280px; scale to the real frame size.
    static func scaledMaxBlur(slider: Float, width: Int, height: Int) -> Float {
        slider * Float(max(width, height)) / 1280
    }
}

/// Speed-video timing: keep every Nth camera frame, play back at a fixed 30 fps.
enum SpeedMath {
    static let outputFPS: Int32 = 30

    static func shouldKeep(frameIndex: Int, speed: Int) -> Bool { frameIndex % max(1, speed) == 0 }

    /// Presentation time (seconds) of the i-th kept frame.
    static func pts(outputIndex i: Int) -> Double { Double(i) / Double(outputFPS) }

    /// Seconds of finished video after `inputFrames` camera frames at `speed`.
    static func outputSeconds(inputFrames: Int, speed: Int) -> Double {
        Double((inputFrames + max(1, speed) - 1) / max(1, speed)) / Double(outputFPS)
    }
}

/// AI depth is relative (bigger = nearer, arbitrary scale). These map it to a stable pseudo-metre range
/// so the same focus-depth and range sliders work for every depth source.
enum DepthMath {
    static let nearest: Float = 0.5, farthest: Float = 5

    /// Blend the running min/max toward this frame's, so the scale doesn't flicker.
    static func smoothRange(previous: (lo: Float, hi: Float)?, lo: Float, hi: Float, alpha: Float = 0.3) -> (lo: Float, hi: Float) {
        guard let p = previous else { return (lo, hi) }
        return (p.lo + (lo - p.lo) * alpha, p.hi + (hi - p.hi) * alpha)
    }

    static func pseudoDepth(raw: Float, lo: Float, hi: Float) -> Float {
        guard hi > lo else { return (nearest + farthest) / 2 }
        let n = min(1, max(0, (raw - lo) / (hi - lo)))      // 1 = nearest
        return nearest + (1 - n) * (farthest - nearest)
    }
}
