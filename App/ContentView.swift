import SwiftUI

struct ContentView: View {
    @StateObject private var cap = CaptureController()
    @State private var showGuide = false
    @State private var guideTask: Task<Void, Never>?
    @State private var pinchBase: Float?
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
        .onAppear { cap.camera.start() }
        .onDisappear { cap.camera.stop() }
    }

    private var preview: some View {
        GeometryReader { geo in
            ZStack {
                PreviewView(renderer: cap.renderer)
                guide(in: geo.size)
                badges
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 8).onChanged { v in
                cap.params.focusY = Float(min(0.95, max(0.05, v.location.y / geo.size.height)))
                flashGuide()
            })
            .simultaneousGesture(SpatialTapGesture().onEnded { v in
                cap.camera.focus(at: CGPoint(x: v.location.x / geo.size.width, y: v.location.y / geo.size.height))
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

    private var badges: some View {
        VStack {
            HStack {
                Text("Band").font(.caption2.weight(.semibold)).padding(.horizontal, 8).padding(.vertical, 3)
                    .background(.black.opacity(0.55), in: .capsule)
                if cap.camera.focusLocked {
                    Text("AE/AF LOCK").font(.caption2.weight(.semibold)).padding(.horizontal, 8).padding(.vertical, 3)
                        .background(amber, in: .capsule).foregroundStyle(.black)
                }
                Spacer()
            }
            Spacer()
        }.padding(10)
    }

    private func guide(in size: CGSize) -> some View {
        Rectangle()
            .fill(.white.opacity(0.06))
            .overlay(alignment: .top) { Rectangle().fill(.white.opacity(0.7)).frame(height: 1) }
            .overlay(alignment: .bottom) { Rectangle().fill(.white.opacity(0.7)).frame(height: 1) }
            .frame(height: size.height * CGFloat(cap.params.band) * 2)
            .position(x: size.width / 2, y: CGFloat(cap.params.focusY) * size.height)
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
