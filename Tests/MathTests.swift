import XCTest
@testable import MiniatureCam

final class MathTests: XCTestCase {
    func testBandRadiusIsZeroInsideBand() {
        XCTAssertEqual(BlurMath.bandRadius(distance: 0.05, band: 0.12, feather: 0.22, maxBlur: 20), 0)
    }

    func testBandRadiusReachesMaxPastFeather() {
        XCTAssertEqual(BlurMath.bandRadius(distance: -0.5, band: 0.12, feather: 0.22, maxBlur: 20), 20, accuracy: 1e-5)
    }

    func testBandRadiusMidRamp() {
        XCTAssertEqual(BlurMath.bandRadius(distance: 0.23, band: 0.12, feather: 0.22, maxBlur: 20), 10, accuracy: 1e-4)
    }

    func testTiltedBandDistance() {
        // 90 degree tilt turns the band vertical: distance depends on x only
        let d = BlurMath.bandDistance(uv: CGPoint(x: 0.9, y: 0.1), focusY: 0.5, angle: .pi / 2, aspect: 1)
        XCTAssertEqual(abs(d), 0.4, accuracy: 1e-5)
        XCTAssertEqual(BlurMath.bandDistance(uv: CGPoint(x: 0.5, y: 0.8), focusY: 0.5, angle: 0, aspect: 0.5), 0.3, accuracy: 1e-5)
    }

    func testBlurScalesWithResolution() {
        XCTAssertEqual(BlurMath.scaledMaxBlur(slider: 20, width: 3840, height: 2160), 60, accuracy: 1e-4)
    }

    func testSpeedKeepsEveryNth() {
        XCTAssertEqual((0..<16).filter { SpeedMath.shouldKeep(frameIndex: $0, speed: 4) }, [0, 4, 8, 12])
        XCTAssertTrue((0..<5).allSatisfy { SpeedMath.shouldKeep(frameIndex: $0, speed: 1) })
    }

    func testPTSIsThirtyFPS() {
        XCTAssertEqual(SpeedMath.pts(outputIndex: 30), 1, accuracy: 1e-9)
        XCTAssertEqual(SpeedMath.pts(outputIndex: 3), 0.1, accuracy: 1e-9)
    }

    func testOutputSeconds() {
        // 60 s of 30 fps camera = 1800 frames; at 8x -> 225 frames -> 7.5 s
        XCTAssertEqual(SpeedMath.outputSeconds(inputFrames: 1800, speed: 8), 7.5, accuracy: 1e-9)
    }
}

final class DepthMathTests: XCTestCase {
    func testDepthRadiusZeroAtFocus() {
        XCTAssertEqual(BlurMath.depthRadius(depth: 2, focusDepth: 2, range: 1, maxBlur: 30), 0)
    }

    func testDepthRadiusSaturates() {
        XCTAssertEqual(BlurMath.depthRadius(depth: 9, focusDepth: 2, range: 1, maxBlur: 30), 30)
        XCTAssertEqual(BlurMath.depthRadius(depth: 2.5, focusDepth: 2, range: 1, maxBlur: 30), 15, accuracy: 1e-4)
    }

    func testInvalidDepthGivesNoDepthBlur() {
        XCTAssertEqual(BlurMath.depthRadius(depth: .nan, focusDepth: 2, range: 1, maxBlur: 30), 0)
        XCTAssertEqual(BlurMath.depthRadius(depth: 0, focusDepth: 2, range: 1, maxBlur: 30), 0)
    }

    func testHybridTakesMaxAndScales() {
        XCTAssertEqual(BlurMath.hybridRadius(band: 10, depth: 20, mix: 1), 20)
        XCTAssertEqual(BlurMath.hybridRadius(band: 10, depth: 20, mix: 0), 10)
        XCTAssertEqual(BlurMath.hybridRadius(band: 30, depth: 20, mix: 1), 30)
    }
}

final class AIDepthMathTests: XCTestCase {
    func testPseudoDepthMapsNearestAndFarthest() {
        XCTAssertEqual(DepthMath.pseudoDepth(raw: 10, lo: 0, hi: 10), DepthMath.nearest, accuracy: 1e-5)
        XCTAssertEqual(DepthMath.pseudoDepth(raw: 0, lo: 0, hi: 10), DepthMath.farthest, accuracy: 1e-5)
        XCTAssertEqual(DepthMath.pseudoDepth(raw: 5, lo: 0, hi: 10), 2.75, accuracy: 1e-5)
    }

    func testPseudoDepthClampsAndHandlesFlatMap() {
        XCTAssertEqual(DepthMath.pseudoDepth(raw: 99, lo: 0, hi: 10), DepthMath.nearest, accuracy: 1e-5)
        XCTAssertEqual(DepthMath.pseudoDepth(raw: 1, lo: 3, hi: 3), 2.75, accuracy: 1e-5)
    }

    func testSmoothRange() {
        let r = DepthMath.smoothRange(previous: (0, 10), lo: 10, hi: 20, alpha: 0.5)
        XCTAssertEqual(r.lo, 5, accuracy: 1e-5)
        XCTAssertEqual(r.hi, 15, accuracy: 1e-5)
        XCTAssertEqual(DepthMath.smoothRange(previous: nil, lo: 1, hi: 2).hi, 2)
    }
}
