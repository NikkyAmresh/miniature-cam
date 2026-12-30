import SwiftUI

struct ContentView: View {
    @StateObject private var cap = CaptureController()
    @State private var showGuide = false
    @State private var guideTask: Task<Void, Never>?
    @State private var pinchBase: Float?
    @State private var showEditor = false
    @State private var showModel = false
    @ObservedObject private var models = ModelStore.shared
    private let speeds = [1, 2, 4, 8, 16]
    private let amber = Color(red: 1, green: 0.71, blue: 0.23)

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                preview
                controls
            }
            if cap.recording { timer }
            if cap.busy { ProgressView("Saving video…").padding().background(.black.opacity(0.8), in: .rect(cornerRadius: 12)) }
            if let m = cap.message { toast(m) }
            if cap.camera.denied {
                Text("Camera access is off. Enable it in Settings > Miniature.").multilineTextAlignment(.center).padding().background(.black)
            }
        }
        .sheet(isPresented: $showEditor, onDismiss: { cap.camera.resume() }) { EditorView(cap: cap) }
        .sheet(isPresented: $showModel) { ModelSheet() }
        .onChange(of: models.state) { st in if st == .ready || st == .notDownloaded { cap.camera.resume() } }
        .onChange(of: showEditor) { open in if open { cap.camera.stop() } }
        .onAppear { cap.camera.start() }
        .onDisappear { cap.camera.stop() }
    }

    private var preview: some View {
        GeometryReader { geo in
            let fit = fitRect(in: geo.size)
            ZStack {
                PreviewView(renderer: cap.renderer)
                guide(in: fit)
                badges
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 8).onChanged { v in
                cap.params.focusY = Float(min(0.95, max(0.05, (v.location.y - fit.minY) / fit.height)))
                flashGuide()
            })
            .simultaneousGesture(SpatialTapGesture().onEnded { v in
                let p = CGPoint(x: min(1, max(0, (v.location.x - fit.minX) / fit.width)), y: min(1, max(0, (v.location.y - fit.minY) / fit.height)))
                cap.camera.focus(at: p)
                cap.focusDepth(at: p)
            })
            .simultaneousGesture(LongPressGesture(minimumDuration: 0.6).onEnded { _ in
                cap.camera.toggleLock()
                UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
            })
            .simultaneousGesture(MagnificationGesture().onChanged { s in
                if pinchBase == nil { pinchBase = cap.params.band }
                cap.params.band = min(0.3, max(0.01, pinchBase! * Float(s)))
                flashGuide()
            }.onEnded { _ in pinchBase = nil })
        }
    }

    /// Where the aspect-fit camera frame sits inside the preview area.
    private func fitRect(in size: CGSize) -> CGRect {
        let a = cap.frameAspect
        let w = min(size.width, size.height * a), h = w / a
        return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
    }

    private var badges: some View {
        VStack {
            HStack {
                if cap.camera.aiPending {
                    Button("AI ↓") { showModel = true }.font(.caption2.weight(.semibold)).padding(.horizontal, 8).padding(.vertical, 3)
                        .background(amber, in: .capsule).foregroundStyle(.black)
                } else { Text(cap.camera.depthKind.badge).font(.caption2.weight(.semibold)).padding(.horizontal, 8).padding(.vertical, 3)
                    .background(.black.opacity(0.55), in: .capsule) }
                if cap.camera.focusLocked {
                    Text("AE/AF LOCK").font(.caption2.weight(.semibold)).padding(.horizontal, 8).padding(.vertical, 3)
                        .background(amber, in: .capsule).foregroundStyle(.black)
                }
                Spacer()
                if !cap.recording {
                    Button("Edit") { showEditor = true }.font(.caption.weight(.semibold)).padding(.horizontal, 10).padding(.vertical, 3)
                        .background(.black.opacity(0.55), in: .capsule)
                }
            }
            Spacer()
        }.padding(10)
    }

    private func guide(in fit: CGRect) -> some View {
        Rectangle()
            .fill(.white.opacity(0.06))
            .overlay(alignment: .top) { Rectangle().fill(.white.opacity(0.7)).frame(height: 1) }
            .overlay(alignment: .bottom) { Rectangle().fill(.white.opacity(0.7)).frame(height: 1) }
            .frame(width: fit.width, height: fit.height * CGFloat(cap.params.band) * 2)
            .position(x: fit.midX, y: fit.minY + CGFloat(cap.params.focusY) * fit.height)
            .opacity(showGuide ? 1 : 0)
            .animation(.easeOut(duration: 0.3), value: showGuide)
            .allowsHitTesting(false)
    }

    private func flashGuide() {
        showGuide = true
        guideTask?.cancel()
        guideTask = Task {
            try? await Task.sleep(nanoseconds: 900_000_000)
            if !Task.isCancelled { showGuide = false }
        }
    }

    private var controls: some View {
        VStack(spacing: 8) {
            slider("Blur", $cap.params.blur, 0...40)
            slider("Focus band", Binding(get: { cap.params.band * 100 }, set: { cap.params.band = $0 / 100 }), 1...20) { flashGuide() }
            slider("Colour", $cap.params.saturation, 1...2.2)
            if cap.camera.depthKind != .none {
                HStack(spacing: 6) {
                    ForEach(BlurMode.allCases) { m in
                        Button(m.label) { cap.params.mode = m }
                            .font(.footnote.weight(cap.params.mode == m ? .semibold : .regular))
                            .padding(.horizontal, 12).padding(.vertical, 5)
                            .background(cap.params.mode == m ? amber : Color(white: 0.14), in: .capsule)
                            .foregroundStyle(cap.params.mode == m ? .black : .gray)
                    }
                }
                if cap.params.mode != .band {
                    slider("Depth range", $cap.params.depthRange, 0.2...5)
                    if cap.params.mode == .hybrid { slider("Depth mix", $cap.params.hybridMix, 0...1) }
                }
            }
            HStack(spacing: 6) {
                ForEach(speeds, id: \.self) { s in
                    Button("\(s)x") { if !cap.recording { cap.speed = s } }
                        .font(.footnote.weight(cap.speed == s ? .semibold : .regular))
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(cap.speed == s ? amber : Color(white: 0.14), in: .capsule)
                        .foregroundStyle(cap.speed == s ? .black : .gray)
                }
            }
            HStack(spacing: 6) {
                ForEach(cap.camera.lenses) { l in
                    Button(l.label) { if !cap.recording { cap.camera.select(l) } }
                        .font(.footnote.weight(cap.camera.lens == l ? .semibold : .regular))
                        .frame(minWidth: 34).padding(.horizontal, 8).padding(.vertical, 5)
                        .background(cap.camera.lens == l ? amber : Color(white: 0.14), in: .capsule)
                        .foregroundStyle(cap.camera.lens == l ? .black : .gray)
                }
                Spacer()
                if cap.camera.hasHardwareDepth {
                    Menu(cap.camera.preferAI ? "Depth: AI" : "Depth: Sensor") {
                        Button("Sensor (LiDAR / dual)") { if !cap.recording { cap.camera.preferAI = false } }
                        Button("AI (Core ML)") { if !cap.recording { cap.camera.preferAI = true } }
                    }.font(.footnote)
                }
                Menu(cap.camera.mode.rawValue) {
                    ForEach(VideoMode.allCases) { m in Button(m.rawValue) { if !cap.recording { cap.camera.setMode(m) } } }
                }.font(.footnote)
            }
            HStack {
                Spacer()
                Button { cap.takePhoto() } label: {
                    Circle().fill(.white).frame(width: 52, height: 52).padding(4).overlay(Circle().stroke(.white, lineWidth: 4))
                }.accessibilityLabel("Photo")
                Spacer().frame(width: 50)
                Button { cap.toggleRecord() } label: {
                    RoundedRectangle(cornerRadius: cap.recording ? 10 : 36)
                        .fill(Color.red).frame(width: cap.recording ? 32 : 52, height: cap.recording ? 32 : 52)
                        .frame(width: 60, height: 60).overlay(Circle().stroke(.white, lineWidth: 4))
                }.accessibilityLabel("Record")
                Spacer()
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 8)
        .background(Color(red: 0.05, green: 0.05, blue: 0.06))
    }

    private func slider(_ title: String, _ value: Binding<Float>, _ range: ClosedRange<Float>, onChange: (() -> Void)? = nil) -> some View {
        HStack {
            Text(title).font(.footnote).foregroundStyle(.gray).frame(width: 78, alignment: .leading)
            Slider(value: value, in: range).tint(amber).onChange(of: value.wrappedValue) { _ in onChange?() }
        }
    }

    private var timer: some View {
        VStack {
            let s = Int(cap.outputSeconds)
            Text(String(format: "REC  →  %d:%02d", s / 60, s % 60))
                .font(.subheadline.monospacedDigit())
                .padding(.horizontal, 10).padding(.vertical, 3).background(.red, in: .rect(cornerRadius: 8))
            Spacer()
        }.padding(.top, 8)
    }

    private func toast(_ m: String) -> some View {
        VStack {
            Spacer()
            Text(m).padding(.horizontal, 14).padding(.vertical, 8).background(.black.opacity(0.85), in: .capsule).padding(.bottom, 300)
        }
    }
}
