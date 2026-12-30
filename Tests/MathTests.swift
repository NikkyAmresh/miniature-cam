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
