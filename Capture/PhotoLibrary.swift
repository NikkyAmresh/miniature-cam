import CoreImage
import Photos
import UIKit

enum PhotoLibrary {
    static func authorized() async -> Bool {
        let s = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        return s == .authorized || s == .limited
    }

    static func savePhoto(_ buffer: CVPixelBuffer) async throws {
        let ci = CIImage(cvPixelBuffer: buffer)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CIContext()
        guard let data = ctx.heifRepresentation(of: ci, format: .BGRA8, colorSpace: space, options: [:])
                ?? ctx.jpegRepresentation(of: ci, colorSpace: space, options: [:]) else {
            throw NSError(domain: "photo", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not encode photo"])
        }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil)
        }
    }

    static func saveVideo(_ url: URL) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            _ = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
        }
        try? FileManager.default.removeItem(at: url)
    }
}
