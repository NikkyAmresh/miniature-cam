import SwiftUI

/// "Download AI depth" sheet: progress, cancel, Wi-Fi only switch, delete.
struct ModelSheet: View {
    @ObservedObject var store = ModelStore.shared
    @Environment(\.dismiss) private var dismiss
    private let amber = Color(red: 1, green: 0.71, blue: 0.23)

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    switch store.state {
                    case .notDownloaded:
                        Text("AI depth lets this phone blur by distance, not just a band. It needs a one-time download (~40 MB).")
                        Button("Download") { store.download() }
                    case .downloading(let p):
                        ProgressView(value: p) { Text("Downloading \(Int(p * 100))%") }
                        Button("Cancel", role: .cancel) { store.cancel() }
                    case .ready:
                        Label("AI depth is ready", systemImage: "checkmark.circle")
                        Button("Delete model", role: .destructive) { store.delete() }
                    case .failed(let msg):
                        Text("Download failed: \(msg)").foregroundStyle(.secondary)
                        Button("Try again") { store.download() }
                    }
                }
                Section {
                    Toggle("Allow mobile data", isOn: $store.allowsCellular)
                } footer: {
                    Text(store.allowsCellular ? "Downloads may use mobile data." : "Wi-Fi only.")
                }
            }
            .navigationTitle("AI depth")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
        }
        .tint(amber)
        .preferredColorScheme(.dark)
        .presentationDetents([.medium])
    }
}
