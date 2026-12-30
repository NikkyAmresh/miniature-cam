import MetalKit
import SwiftUI

struct PreviewView: UIViewRepresentable {
    let renderer: Renderer
    func makeUIView(context: Context) -> MTKView { renderer.makeView() }
    func updateUIView(_ uiView: MTKView, context: Context) {}
}
