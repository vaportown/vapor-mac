import SwiftUI
import VaporML

public struct LocalModelSettings: View {
    @State private var models: [LocalModelDownload] = []
    @State private var installing: String?
    @State private var error: String?

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VaporSectionHeader("On-device models")
            ForEach(models) { model in
                HStack {
                    LocalModelLabel(modelID: model.id)
                    Spacer()
                    if model.installed {
                        Text("Installed").foregroundStyle(VaporTheme.inkMuted)
                    } else {
                        Button(installing == model.id ? "Downloading…" :
                            "Download " + ByteCountFormatter.string(fromByteCount: model.bytes, countStyle: .file)) {
                            installing = model.id
                            error = nil
                            Task {
                                defer { installing = nil }
                                do {
                                    try await model.install()
                                    models = try LocalModelDownload.inventory()
                                } catch { self.error = error.localizedDescription }
                            }
                        }.buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                            .disabled(installing != nil)
                    }
                }.font(VaporFont.regular(11))
            }
            if let error { Text(error).font(VaporFont.regular(11)).foregroundStyle(VaporTheme.warn) }
        }.task {
            do { models = try LocalModelDownload.inventory() }
            catch { self.error = error.localizedDescription }
        }
    }
}
