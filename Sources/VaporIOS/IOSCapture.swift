// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AVFoundation
import CoreTransferable
import PDFKit
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import VaporMacCore
import VaporUI

private struct SelectedPhoto: Transferable {
    let capture: ReviewedCapture
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            SelectedPhoto(capture: try CaptureImport.photo(CaptureImport.read(received.file)))
        }
    }
}

private struct CaptureCamera: UIViewControllerRepresentable {
    let finish: (UIImage?) -> Void

    @MainActor final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        let finish: (UIImage?) -> Void
        init(_ finish: @escaping (UIImage?) -> Void) { self.finish = finish }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { finish(nil) }
        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            finish(info[.originalImage] as? UIImage)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(finish) }
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let camera = UIImagePickerController()
        camera.sourceType = .camera
        camera.mediaTypes = [UTType.image.identifier]
        camera.delegate = context.coordinator
        return camera
    }
    func updateUIViewController(_ camera: UIImagePickerController, context: Context) {}
}

struct IOSCapture: View {
    let draft: CurrentPromptDraft
    @Binding var loading: Bool
    let stillCurrent: () -> Bool
    @Environment(\.scenePhase) private var phase
    @State private var selected: PhotosPickerItem?
    @State private var camera: Pick?
    @State private var file: Pick?
    @State private var request: UUID?
    @State private var error: String?
    private struct Pick: Identifiable { let id = UUID() }

    // spec[impl files.definition.explicit-act]
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let capture = draft.body.capture {
                CapturePreview(capture: capture)
                    .id(capture)
                    .privacySensitive()
                Button("Remove attachment") { draft.edit(capture: nil) }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack { actions }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading) { actions }
                }
                .disabled(loading)
                if loading { Text("Preparing copy…").font(IOSType.meta) }
                if let error { Text(error).font(IOSType.meta).foregroundStyle(VaporTheme.err) }
            }
        }
        .buttonStyle(.ios(.secondary))
        .onChange(of: selected) { _, item in
            guard let item, stillCurrent() else { return }
            selected = nil
            let pick = begin()
            load(pick) { try await item.loadTransferable(type: SelectedPhoto.self)?.capture }
        }
        .fullScreenCover(item: $camera) { pick in
            CaptureCamera { photo in
                guard request == pick.id, stillCurrent() else { return }
                camera = nil
                guard let photo else { reset(); return }
                let data = photo.jpegData(compressionQuality: 0.92)
                load(pick) { try CaptureImport.photo(data ?? Data()) }
            }
            .ignoresSafeArea()
        }
        .reviewedDocumentPicker(selection: $file, types: [.image, .pdf, .plainText]) { pick, url in
            guard request == pick.id, stillCurrent() else { return }
            file = nil
            guard let url else { reset(); return }
            load(pick) { try CaptureImport.file(url) }
        }
        .onChange(of: phase) { _, value in if value == .background { reset() } }
        .onDisappear { if camera == nil && file == nil { reset() } }
    }

    @ViewBuilder private var actions: some View {
        PhotosPicker("Photos…", selection: $selected, matching: .images)
        Button("Camera…") {
            guard stillCurrent() else { return }
            guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
                error = "Camera unavailable. Choose a photo or file."
                return
            }
            let pick = begin()
            Task {
                guard request == pick.id, stillCurrent() else { return }
                let allowed = await AVCaptureDevice.requestAccess(for: .video)
                guard request == pick.id, stillCurrent() else { return }
                guard allowed else {
                    error = "Allow camera access in Settings or choose a photo."
                    reset()
                    return
                }
                camera = pick
            }
        }
        Button("Files…") { if stillCurrent() { file = begin() } }
    }

    private func begin() -> Pick {
        let pick = Pick()
        error = nil
        request = pick.id
        loading = true
        return pick
    }

    private func reset() {
        request = nil
        file = nil
        camera = nil
        loading = false
    }

    private func load(_ pick: Pick, read: @escaping @Sendable () async throws -> ReviewedCapture?) {
        Task {
            guard request == pick.id, stillCurrent() else { return }
            let result = await Task.detached(priority: .userInitiated) { try? await read() }.value
            guard request == pick.id, stillCurrent() else { return }
            defer { reset() }
            guard let result else {
                error = "Choose an image up to 24 MiB, or an unlocked PDF or UTF-8 text file up to 256 KiB."
                return
            }
            guard draft.body.capture == nil else { return }
            draft.edit(capture: result)
        }
    }
}

struct CapturePreview: View {
    let capture: ReviewedCapture
    @State private var readingPDF = false
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch capture.kind {
            case .jpeg:
                if let image = UIImage(data: capture.data) {
                    Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 200)
                        .accessibilityLabel("Photo preview")
                }
                Text("Vapor saves a smaller JPEG copy without the original metadata in this draft.")
            case .text:
                IOSPlainTextPreview(text: String(decoding: capture.data, as: UTF8.self), lines: 8)
                Text("The draft includes the full text file.")
            case .pdf:
                if let pdf = PDFDocument(data: capture.data), let sheet = pdf.page(at: 0) {
                    Image(uiImage: sheet.thumbnail(of: CGSize(width: 600, height: 600), for: .mediaBox))
                        .resizable().scaledToFit().frame(maxHeight: 200).accessibilityLabel("PDF preview")
                    Button(pdf.pageCount == 1 ? "Read PDF" : "Read all \(pdf.pageCount) pages") { readingPDF = true }
                        .buttonStyle(.ios(.secondary))
                        .sheet(isPresented: $readingPDF) {
                            VStack(spacing: 0) {
                                IOSSheetHeader(title: "PDF preview", cancelTitle: "Done", onCancel: { readingPDF = false }) { EmptyView() }
                                // Render only the visible thumbnails. Attachments
                                // stay inert, including form controls and links.
                                ScrollView {
                                    LazyVStack(spacing: 12) {
                                        ForEach(0..<pdf.pageCount, id: \.self) { index in
                                            PDFPreviewPage(document: pdf, index: index)
                                        }
                                    }.padding(IOSMetric.gutter)
                                }
                            }.background(VaporTheme.panelBg).privacySensitive()
                        }
                }
                Text("The draft includes the full PDF and its metadata.")
            }
            Text(ByteCountFormatter.string(fromByteCount: Int64(capture.data.count), countStyle: .file))
        }
        .font(IOSType.meta)
    }
}

private struct PDFPreviewPage: View {
    let document: PDFDocument
    let index: Int

    var body: some View {
        VStack(spacing: 6) {
            if let page = document.page(at: index) {
                Image(uiImage: page.thumbnail(of: CGSize(width: 1_024, height: 1_024), for: .mediaBox))
                    .resizable().scaledToFit().accessibilityHidden(true)
            } else {
                Text("Page unavailable").font(IOSType.meta)
            }
            Text("Page \(index + 1) of \(document.pageCount)").font(IOSType.meta)
        }
    }
}

/// Let people check the entire text without changing the draft or adding it.
struct IOSPlainTextPreview: View {
    let text: String
    let lines: Int
    @State private var reading = false
    @State private var limit = 8_192

    var body: some View {
        if text.count <= 80 && !text.contains(where: \.isNewline) {
            Text(verbatim: text)
        } else {
            Text(verbatim: String(text.prefix(1_200))).lineLimit(lines)
            Button("Read full text") { limit = 8_192; reading = true }
                .buttonStyle(.ios(.secondary))
                .sheet(isPresented: $reading) {
                    VStack(spacing: 0) {
                        IOSSheetHeader(title: "Text preview", cancelTitle: "Done", onCancel: { reading = false }) { EmptyView() }
                        VaporSmoothScrollView {
                            VStack(alignment: .leading, spacing: 12) {
                                Text(verbatim: String(text.prefix(limit))).font(IOSType.body).textSelection(.enabled)
                                if text.count > limit {
                                    VaporPageFooter("More text", limit: $limit, step: 8_192)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(IOSMetric.gutter)
                        }
                    }.background(VaporTheme.panelBg).privacySensitive()
                }
        }
    }
}
