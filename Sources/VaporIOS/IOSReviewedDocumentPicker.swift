// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Each system Files presentation has its own one-use delegate and import purpose.
struct IOSReviewedDocumentPicker: UIViewControllerRepresentable {
    var contentTypes: [UTType] = [.json]
    let finish: (URL?) -> Void

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private var completion: ((URL?) -> Void)?
        init(_ completion: @escaping (URL?) -> Void) { self.completion = completion }
        private func complete(_ url: URL?) {
            let action = completion
            completion = nil
            action?(url)
        }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            complete(urls.count == 1 ? urls[0] : nil)
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { complete(nil) }
    }

    func makeCoordinator() -> Coordinator { Coordinator(finish) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: false)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
}

extension View {
    /// A system picker grants access to the one document the person selects.
    func reviewedDocumentPicker<Selection: Identifiable>(
        selection: Binding<Selection?>, contentTypes: @escaping (Selection) -> [UTType] = { _ in [.json] },
        finish: @escaping (Selection, URL?) -> Void
    ) -> some View {
        // Files dismisses itself before delivering its selected URL. Only its delegate
        // consumes the intent. Backgrounding and an explicit replacement can revoke it.
        sheet(item: selection) { selected in
            IOSReviewedDocumentPicker(contentTypes: contentTypes(selected)) { file in finish(selected, file) }
                .interactiveDismissDisabled()
                .ignoresSafeArea()
        }
    }
}
