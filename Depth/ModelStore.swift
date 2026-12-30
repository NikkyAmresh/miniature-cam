import AppleArchive
import CoreML
import CryptoKit
import Foundation
import System

/// Downloads, verifies and stores the Core ML depth model on demand, so the app itself stays small.
@MainActor
final class ModelStore: ObservableObject {
    enum State: Equatable {
        case notDownloaded
        case downloading(Double)
        case ready
        case failed(String)
    }

    static let shared = ModelStore()

    nonisolated static let modelName = "DepthAnythingV2SmallF16"
    nonisolated static let primaryURL = URL(string: "https://github.com/NikkyAmresh/miniature-cam/releases/download/model-v1/DepthAnythingV2SmallF16.mlmodelc.aar")!
    /// SHA-256 of the .aar published by the "Publish AI depth model" workflow.
    nonisolated static let expectedSHA256 = "4045463a4c5963e1a272a535ef593616f3b55b7bc43dcbbb43f3bab52c53d3fb"
    nonisolated static let fallbackBase = "https://huggingface.co/apple/coreml-depth-anything-v2-small/resolve/main/DepthAnythingV2SmallF16.mlpackage/"
    nonisolated static let fallbackFiles = ["Manifest.json", "Data/com.apple.CoreML/model.mlmodel", "Data/com.apple.CoreML/weights/weight.bin"]
    nonisolated static let fallbackWeights: [Double] = [0.01, 0.01, 0.98]
    private static let cellularKey = "modelAllowsCellular"

    @Published private(set) var state: State
    @Published var allowsCellular: Bool { didSet { UserDefaults.standard.set(allowsCellular, forKey: Self.cellularKey) } }

    private var resumeData: Data?
    private var task: Task<Void, Never>?
    private var downloader: FileDownloader?

    private init() {
        allowsCellular = UserDefaults.standard.bool(forKey: Self.cellularKey)
        state = Self.isInstalled ? .ready : .notDownloaded
    }

    // MARK: pure helpers (unit tested)

    nonisolated static func modelsDirectory(appSupport: URL) -> URL { appSupport.appendingPathComponent("Models", isDirectory: true) }
    nonisolated static func modelURL(appSupport: URL) -> URL {
        modelsDirectory(appSupport: appSupport).appendingPathComponent(modelName + ".mlmodelc", isDirectory: true)
    }
    nonisolated static var appSupport: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }
    nonisolated static var installedURL: URL { modelURL(appSupport: appSupport) }
    nonisolated static var isInstalled: Bool {
        FileManager.default.fileExists(atPath: installedURL.appendingPathComponent("coremldata.bin").path)
    }

    nonisolated static func sha256Hex(of url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var hasher = SHA256()
        while let chunk = try h.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func matches(_ url: URL, expected: String) -> Bool {
        (try? sha256Hex(of: url))?.lowercased() == expected.lowercased()
    }

    // MARK: actions

    func download() {
        if case .downloading = state { return }
        state = .downloading(0)
        task = Task { await run() }
    }

    func cancel() {
        downloader?.cancel { [weak self] data in Task { @MainActor in self?.resumeData = data } }
        task?.cancel()
    }

    func delete() {
        cancel()
        try? FileManager.default.removeItem(at: Self.installedURL)
        resumeData = nil
        state = .notDownloaded
    }

    private func run() async {
        do {
            do {
                try await downloadPrimary()
            } catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
                state = .downloading(0)
                try await downloadFallback()
            }
            state = .ready
        } catch is CancellationError {
            state = .notDownloaded
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    private func downloadPrimary() async throws {
        let dl = FileDownloader { [weak self] p in Task { @MainActor in self?.state = .downloading(p) } }
        downloader = dl
        let file = try await dl.download(Self.primaryURL, resume: resumeData, cellular: allowsCellular)
        resumeData = nil
        defer { try? FileManager.default.removeItem(at: file) }
        guard Self.matches(file, expected: Self.expectedSHA256) else { throw Self.fail("Download did not match its checksum") }
        let staging = try Self.makeStaging()
        try Self.extract(archive: file, into: staging)
        try Self.install(staging.appendingPathComponent(Self.modelName + ".mlmodelc"), staging: staging)
    }

    private func downloadFallback() async throws {
        let staging = try Self.makeStaging()
        let pkg = staging.appendingPathComponent(Self.modelName + ".mlpackage")
        var done = 0.0
        for (i, f) in Self.fallbackFiles.enumerated() {
            let weight = Self.fallbackWeights[i], base = done
            let dl = FileDownloader { [weak self] p in Task { @MainActor in self?.state = .downloading(base + weight * p) } }
            downloader = dl
            let tmp = try await dl.download(URL(string: Self.fallbackBase + f)!, resume: nil, cellular: allowsCellular)
            let dest = pkg.appendingPathComponent(f)
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: tmp, to: dest)
            done += weight
        }
        let compiled = try await MLModel.compileModel(at: pkg)
        let renamed = staging.appendingPathComponent(Self.modelName + ".mlmodelc")
        try FileManager.default.moveItem(at: compiled, to: renamed)
        try Self.install(renamed, staging: staging)
    }

    // MARK: file work

    private nonisolated static func makeStaging() throws -> URL {
        let dir = modelsDirectory(appSupport: appSupport)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var dirURL = dir
        var rv = URLResourceValues(); rv.isExcludedFromBackup = true
        try? dirURL.setResourceValues(rv)
        let staging = dir.appendingPathComponent(".staging-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        return staging
    }

    private nonisolated static func install(_ compiled: URL, staging: URL) throws {
        defer { try? FileManager.default.removeItem(at: staging) }
        let fm = FileManager.default
        guard fm.fileExists(atPath: compiled.appendingPathComponent("coremldata.bin").path) else { throw fail("Model files are incomplete") }
        let dest = installedURL
        if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
        try fm.moveItem(at: compiled, to: dest)
    }

    private nonisolated static func extract(archive: URL, into dir: URL) throws {
        guard let src = ArchiveByteStream.fileStream(path: FilePath(archive.path), mode: .readOnly, options: [], permissions: FilePermissions(rawValue: 0o644)),
              let decomp = ArchiveByteStream.decompressionStream(readingFrom: src),   // `aa archive` output is LZFSE-compressed (magic pbze)
              let decode = ArchiveStream.decodeStream(readingFrom: decomp),
              let out = ArchiveStream.extractStream(extractingTo: FilePath(dir.appendingPathComponent(modelName + ".mlmodelc").path),
                                                    flags: [.ignoreOperationNotPermitted])
        else { throw fail("Cannot open the model archive") }
        defer { try? out.close(); try? decode.close(); try? decomp.close(); try? src.close() }
        try FileManager.default.createDirectory(at: dir.appendingPathComponent(modelName + ".mlmodelc"), withIntermediateDirectories: true)
        _ = try ArchiveStream.process(readingFrom: decode, writingTo: out)
    }

    nonisolated static func fail(_ m: String) -> NSError {
        NSError(domain: "ModelStore", code: 1, userInfo: [NSLocalizedDescriptionKey: m])
    }
}

/// One URLSession download task with progress; on cancel it hands back resume data.
final class FileDownloader: NSObject, URLSessionDownloadDelegate {
    private let onProgress: (Double) -> Void
    private var session: URLSession!
    private var task: URLSessionDownloadTask?
    private var cont: CheckedContinuation<URL, Error>?
    private var finished: URL?
    private var statusError: Error?

    init(onProgress: @escaping (Double) -> Void) { self.onProgress = onProgress }

    func download(_ url: URL, resume: Data?, cellular: Bool) async throws -> URL {
        let cfg = URLSessionConfiguration.default
        cfg.allowsCellularAccess = cellular
        cfg.waitsForConnectivity = false
        session = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<URL, Error>) in
                cont = c
                let t = resume.map { session.downloadTask(withResumeData: $0) } ?? session.downloadTask(with: url)
                task = t
                t.resume()
            }
        } onCancel: { [weak self] in self?.task?.cancel() }
    }

    func cancel(resumeData: @escaping (Data?) -> Void) {
        task?.cancel(byProducingResumeData: resumeData)
    }

    func urlSession(_ s: URLSession, downloadTask t: URLSessionDownloadTask, didWriteData _: Int64, totalBytesWritten w: Int64, totalBytesExpectedToWrite e: Int64) {
        if e > 0 { onProgress(Double(w) / Double(e)) }
    }

    func urlSession(_ s: URLSession, downloadTask t: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let http = t.response as? HTTPURLResponse, http.statusCode != 200 {
            statusError = ModelStore.fail("Server returned \(http.statusCode)")
            return
        }
        let keep = FileManager.default.temporaryDirectory.appendingPathComponent("dl-" + UUID().uuidString)
        do { try FileManager.default.moveItem(at: location, to: keep); finished = keep } catch { statusError = error }
    }

    func urlSession(_ s: URLSession, task t: URLSessionTask, didCompleteWithError error: Error?) {
        let c = cont; cont = nil
        if let error { c?.resume(throwing: error) }
        else if let statusError { c?.resume(throwing: statusError) }
        else if let finished { c?.resume(returning: finished) }
        else { c?.resume(throwing: ModelStore.fail("No file received")) }
    }
}
