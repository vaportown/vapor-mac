// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporML

/// spec[impl settings.local-models.hidden]
/// Lists the optional on-device models with their download sizes. Internal only: Settings shows it in
/// its diagnostics section when `showsInternalList` is true. Hiding the list changes no model, download,
/// or preference: installed models stay on disk and keep serving dictation and the ML socket.
public struct LocalModelSettings: View {
    /// The defaults key that shows the list, for example
    /// `defaults write town.vapor.mac VaporShowLocalModels -bool YES` on Mac.
    public static let internalFlag = "VaporShowLocalModels"

    /// Off unless the internal flag is set.
    public static func showsInternalList(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: internalFlag)
    }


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
