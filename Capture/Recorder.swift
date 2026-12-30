import AVFoundation
import CoreVideo

/// Writes rendered frames. 1x keeps camera timing and mic audio; Nx keeps every Nth frame at 30 fps, silent.
final class Recorder {
    let url: URL
    let speed: Int
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let audio: AVAssetWriterInput?
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private var seen = 0
    private(set) var written = 0
    private var t0: CMTime?

    var pool: CVPixelBufferPool? { adaptor.pixelBufferPool }

    init(width: Int, height: Int, speed: Int, withAudio: Bool, offline: Bool = false) throws {
        self.speed = speed
        url = FileManager.default.temporaryDirectory.appendingPathComponent("miniature-\(UUID().uuidString).mov")
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: width * height * 4],
        ])
        video.expectsMediaDataInRealTime = !offline
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        writer.add(video)
        if withAudio && speed == 1 {
            let a = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVNumberOfChannelsKey: 1, AVSampleRateKey: 44100, AVEncoderBitRateKey: 96000,
            ])
            a.expectsMediaDataInRealTime = true
            writer.add(a)
            audio = a
        } else { audio = nil }
        writer.startWriting()
    }

    var isReady: Bool { video.isReadyForMoreMediaData }

    /// Speed logic only (no readiness check), for offline processing that waits on `isReady` instead.
    func nextKeeps() -> Bool {
        defer { seen += 1 }
        return SpeedMath.shouldKeep(frameIndex: seen, speed: speed)
    }

    /// True if this camera frame should be rendered and appended (call once per camera frame).
    func wantsFrame() -> Bool {
        defer { seen += 1 }
        return SpeedMath.shouldKeep(frameIndex: seen, speed: speed) && video.isReadyForMoreMediaData
    }

    func append(_ buffer: CVPixelBuffer, cameraTime: CMTime) {
        if t0 == nil { t0 = cameraTime; writer.startSession(atSourceTime: .zero) }
        let pts = speed == 1 ? CMTimeSubtract(cameraTime, t0!)
                             : CMTime(seconds: SpeedMath.pts(outputIndex: written), preferredTimescale: 600)
        if adaptor.append(buffer, withPresentationTime: pts) { written += 1 }
    }

    func appendAudio(_ sample: CMSampleBuffer) {
        guard let audio, let t0, audio.isReadyForMoreMediaData else { return }
        let pts = CMTimeSubtract(CMSampleBufferGetPresentationTimeStamp(sample), t0)
        guard pts >= .zero, let shifted = try? sample.withRetimed(to: pts) else { return }
        audio.append(shifted)
    }

    func finish() async -> URL? {
        guard t0 != nil, written > 1 else { writer.cancelWriting(); return nil }
        video.markAsFinished(); audio?.markAsFinished()
        await writer.finishWriting()
        return writer.status == .completed ? url : nil
    }
}

private extension CMSampleBuffer {
    func withRetimed(to pts: CMTime) throws -> CMSampleBuffer {
        var info = CMSampleTimingInfo(duration: CMSampleBufferGetDuration(self), presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var out: CMSampleBuffer?
        let st = CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: self, sampleTimingEntryCount: 1,
                                                       sampleTimingArray: &info, sampleBufferOut: &out)
        guard st == noErr, let out else { throw NSError(domain: "retime", code: Int(st)) }
        return out
    }
}
