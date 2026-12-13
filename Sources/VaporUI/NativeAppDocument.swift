// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import UniformTypeIdentifiers
import VaporMacCore
#if os(iOS)
import UIKit
#endif

/// Only the signed bytes from Share cross this boundary. No private app records
/// enter a document, a file provider, or an activity item.
struct NativeAppDocument: FileDocument, Identifiable {
    static var readableContentTypes: [UTType] { [.json] }
    let id = UUID()
    let bytes: Data
    let filename: String

    init(file: String, review: NativeAppReview) {
        bytes = Data(file.utf8)
        let parts = review.definition.name.components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        let words = parts.joined(separator: "-")
        let stem = words.isEmpty || words.utf8.count > 140 ? "App" : words
        let kind = review.kind == .suggest ? "vapor-proposal" : "vapor-app"
        filename = "\(stem)-v\(review.definition.version).\(kind).json"
    }

    init(configuration: ReadConfiguration) throws {
        // Reading a design goes through the bounded native preview instead.
        throw NativeAppsError("Use Open app to preview this file.")
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: bytes)
    }
}

struct NativeAppFiles: ViewModifier {
    @Bindable var model: NativeAppsModel

    func body(content: Content) -> some View {
        content
            .fileImporter(isPresented: $model.choosingFile, allowedContentTypes: [.json, .data]) { result in
                switch result {
                case .success(let url):
                    Task { await model.previewFile(url) }
                case .failure:
                    model.error = "Could not open the file. Choose the app file again."
                }
            }
            #if os(iOS)
            .sheet(item: $model.export) { document in
                NativeAppShare(document: document)
                    .presentationDetents([.medium, .large])
            }
            #else
            .fileExporter(isPresented: Binding(
                get: { model.export != nil },
                set: { if !$0 { model.export = nil } }
            ), document: model.export, contentType: .json,
                          defaultFilename: model.export?.filename) { result in
                if case .failure = result { model.error = "Could not save the file. Choose Share to try again." }
                model.export = nil
            }
            #endif
    }
}

#if os(iOS)
private struct NativeAppShare: UIViewControllerRepresentable {
    let document: NativeAppDocument

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let provider = NSItemProvider()
        provider.suggestedName = document.filename
        let data = document.bytes
        provider.registerDataRepresentation(forTypeIdentifier: UTType.json.identifier, visibility: .all) { completion in
            completion(data, nil)
            return nil
        }
        return UIActivityViewController(activityItemsConfiguration: UIActivityItemsConfiguration(itemProviders: [provider]))
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
#endif
