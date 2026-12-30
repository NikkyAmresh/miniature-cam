import AVFoundation
import PhotosUI
import SwiftUI

struct PickedMovie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { SentTransferredFile($0.url) } importing: { received in
            let dst = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + received.file.pathExtension)
            try FileManager.default.copyItem(at: received.file, to: dst)
            return PickedMovie(url: dst)
        }
    }
}

/// Re-renders a library video through the same Renderer (band, AI depth or hybrid) and Recorder as the live camera.
@MainActor
final class LibraryEditor: ObservableObject {
    @Published var progress: Double = 0
    @Published var working = false
    @Published var status: String?
    private var task: Task<Void, Never>?

    func start(url: URL, params: TiltParams, speed: Int, useAI: Bool, renderer: Renderer) {
        guard !working else { return }
        working = true; progress = 0; status = nil
        task = Task {
            do {
                let out = try await Self.process(url: url, params: params, speed: speed, useAI: useAI, renderer: renderer) { p in
                    Task { @MainActor in self.progress = p }
                }
                guard await PhotoLibrary.authorized() else { status = "Allow Photos access in Settings"; working = false; return }
                try await PhotoLibrary.saveVideo(out)
                status = "Saved to Photos"
            } catch is CancellationError {
                status = "Cancelled"
            } catch {
                status = "Failed: \(error.localizedDescription)"
            }
            working = false
        }
    }

    func cancel() { task?.cancel() }

    private nonisolated static func process(url: URL, params: TiltParams, speed: Int, useAI: Bool, renderer: Renderer,
                                            progress: @escaping (Double) -> Void) async throws -> URL {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw fail("No video track") }
        let duration = max(try await asset.load(.duration).seconds, 0.001)
        let comp = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: asset)   // applies rotation
        let size = comp.renderSize

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderVideoCompositionOutput(videoTracks: [track], videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        output.videoComposition = comp
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? fail("Cannot read video") }

        let rec = try Recorder(width: Int(size.width), height: Int(size.height), speed: speed, withAudio: false, offline: true)
        let ml = useAI ? MLDepth() : nil
        var p = params
        if useAI && ml == nil { p.mode = .band }
        var kept = 0
        var focusSet = false

        while let sb = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let pb = CMSampleBufferGetImageBuffer(sb), rec.nextKeeps() else { continue }
            while !rec.isReady { try await Task.sleep(nanoseconds: 4_000_000) }
            var tex: MTLTexture?
            if let ml { tex = ml.depthSync(for: pb, reuse: speed == 1 && kept % 2 == 1) }   // 1x: model every 2nd frame
            if ml != nil, !focusSet, let d = ml?.value(atNormalized: CGPoint(x: 0.5, y: 0.5)) { p.focusDepth = d; focusSet = true }
            var out: CVPixelBuffer?
            if let pool = rec.pool { CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) }
            guard let out else { continue }
            renderer.render(pb, depth: tex, params: p, into: out)
            rec.append(out, cameraTime: CMSampleBufferGetPresentationTimeStamp(sb))
            kept += 1
            progress(min(1, CMSampleBufferGetPresentationTimeStamp(sb).seconds / duration))
        }
        guard let result = await rec.finish() else { throw fail("Video too short") }
        return result
    }

    private nonisolated static func fail(_ m: String) -> NSError {
        NSError(domain: "LibraryEditor", code: 1, userInfo: [NSLocalizedDescriptionKey: m])
    }
}

struct EditorView: View {
    @ObservedObject var cap: CaptureController
    @StateObject private var editor = LibraryEditor()
    @Environment(\.dismiss) private var dismiss
    @State private var item: PhotosPickerItem?
    @State private var movie: PickedMovie?
    @ObservedObject private var models = ModelStore.shared
    @State private var showModel = false
    @State private var speed = 1
    @State private var params = TiltParams()
    private let amber = Color(red: 1, green: 0.71, blue: 0.23)

    var body: some View {
        NavigationStack {
            Form {
                Section("Video") {
                    PhotosPicker(selection: $item, matching: .videos) { Label(movie == nil ? "Choose a video" : "Choose another", systemImage: "video") }
                    if movie != nil { Text("Video loaded").foregroundStyle(.secondary) }
                }
                Section("Look") {
                    if !MLDepth.isAvailable {
                        Button { showModel = true } label: { Label("Download AI depth (~40 MB) for distance blur", systemImage: "arrow.down.circle") }
                        Text("Without it the video uses the band blur.").font(.footnote).foregroundStyle(.secondary)
                    }
                    Picker("Blur", selection: $params.mode) {
                        Text("Band").tag(BlurMode.band)
                        if MLDepth.isAvailable { Text("AI depth").tag(BlurMode.depth); Text("Hybrid").tag(BlurMode.hybrid) }
                    }.pickerStyle(.segmented)
                    LabeledContent("Blur") { Slider(value: $params.blur, in: 0...40) }
                    LabeledContent("Band") { Slider(value: Binding(get: { params.band * 100 }, set: { params.band = $0 / 100 }), in: 1...20) }
                    LabeledContent("Colour") { Slider(value: $params.saturation, in: 1...2.2) }
                    if params.mode != .band { LabeledContent("Depth range") { Slider(value: $params.depthRange, in: 0.2...5) } }
                    Picker("Speed", selection: $speed) { ForEach([1, 2, 4, 8, 16], id: \.self) { Text("\($0)x").tag($0) } }.pickerStyle(.segmented)
                    if speed == 1 { Text("Output has no sound.").font(.footnote).foregroundStyle(.secondary) }
                }
                Section {
                    if editor.working {
                        ProgressView(value: editor.progress)
                        Button("Cancel", role: .cancel) { editor.cancel() }
                    } else {
                        Button("Render and save") {
                            if let movie { editor.start(url: movie.url, params: params, speed: speed, useAI: params.mode != .band, renderer: cap.renderer) }
                        }.disabled(movie == nil)
                    }
                    if let s = editor.status { Text(s).foregroundStyle(.secondary) }
                }
            }
            .sheet(isPresented: $showModel) { ModelSheet() }
            .navigationTitle("Edit library video")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() }.disabled(editor.working) } }
            .onChange(of: item) { new in
                Task { if let m = try? await new?.loadTransferable(type: PickedMovie.self) { movie = m } }
            }
            .onAppear { params = cap.params; if params.mode == .hybrid && !MLDepth.isAvailable { params.mode = .band } }
        }
        .tint(amber)
        .preferredColorScheme(.dark)
    }
}
