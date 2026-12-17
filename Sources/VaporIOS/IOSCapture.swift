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
                if let error { Text(error).font(IOSType.caption).foregroundStyle(VaporTheme.err) }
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
    @State private var pageLimit = 4
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch capture.kind {
            case .jpeg:
                if let image = UIImage(data: capture.data) {
                    Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 200)
                        .accessibilityLabel("Photo preview")
                }
                Text("Vapor saves a smaller JPEG copy without the original metadata in this draft.").font(VaporFont.reading(13))
            case .text:
                IOSPlainTextPreview(text: String(decoding: capture.data, as: UTF8.self), lines: 8, size: 12.5)
                Text("The draft includes the full text file.").font(IOSType.caption)
            case .pdf:
                if let count = PDFDocument(data: capture.data)?.pageCount, count > 0 {
                    Button(readingPDF ? "Close PDF preview" : count == 1 ? "Read PDF" : "Read all \(count) pages") {
                        pageLimit = 4
                        readingPDF.toggle()
                    }
                    .buttonStyle(.ios(.secondary))
                    .accessibilityIdentifier("vapor.capture.readPDF")
                    if readingPDF {
                        VaporWindowedColumn(count: min(pageLimit, count), height: 416) { index in
                            PDFPreviewPage(data: capture.data, index: index, count: count)
                        }
                        if pageLimit < count {
                            VaporPageFooter("More pages", limit: $pageLimit, step: 4)
                        } else if count > 1 {
                            Button("Close PDF preview") { readingPDF = false }.buttonStyle(.ios(.secondary))
                        }
                    } else {
                        PDFPreviewPage(data: capture.data, index: 0, count: count)
                            .frame(height: 200).accessibilityLabel("PDF preview")
                    }
                } else {
                    Text("PDF preview unavailable").font(IOSType.caption)
                }
                Text("The draft includes the full PDF and its metadata.").font(IOSType.caption)
            }
            Text(ByteCountFormatter.string(fromByteCount: Int64(capture.data.count), countStyle: .file))
        }
        .font(IOSType.meta)
    }
}

/// Draw inert thumbnails only. A file cannot open links or activate a form.
/// Each load uses a private PDFDocument away from the main actor, so pages
/// can leave the viewport without sharing a live document or retaining images.
private struct PDFPreviewPage: View {
    let data: Data
    let index: Int
    let count: Int
    @State private var image: UIImage?
    @State private var unavailable = false

    var body: some View {
        VStack(spacing: 6) {
            if let image {
                Image(uiImage: image).resizable().scaledToFit().accessibilityHidden(true)
            } else {
                Text(unavailable ? "Page unavailable" : "Loading page…")
                    .font(IOSType.meta).frame(maxHeight: .infinity)
            }
            Text("Page \(index + 1) of \(count)").font(IOSType.meta).fixedSize()
        }
        .padding(.vertical, 6)
        .task(id: index) {
            guard image == nil else { return }
            let result = await Self.thumbnail(data: data, index: index)
            guard !Task.isCancelled else { return }
            image = result
            unavailable = result == nil
        }
    }

    nonisolated private static func thumbnail(data: Data, index: Int) async -> UIImage? {
        guard !Task.isCancelled, let page = PDFDocument(data: data)?.page(at: index) else { return nil }
        return page.thumbnail(of: CGSize(width: 1_024, height: 1_024), for: .mediaBox)
    }
}

/// Let people check the entire text without changing the draft or adding it.
struct IOSPlainTextPreview: View {
    let text: String
    let lines: Int
    var size: CGFloat = 13
    @State private var reading = false
    @State private var limit = 8_192

    var body: some View {
        if text.count <= 80 && !text.contains(where: \.isNewline) {
            Text(verbatim: text).font(VaporFont.code(size))
        } else {
            Button(reading ? "Close text preview" : "Read full text") {
                limit = 8_192
                reading.toggle()
            }
            .buttonStyle(.ios(.secondary))
            .accessibilityIdentifier("vapor.capture.readText")
            if reading {
                Text(verbatim: String(text.prefix(limit)))
                    .font(VaporFont.code(14)).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if text.count > limit {
                    VaporPageFooter("More text", limit: $limit, step: 8_192)
                } else {
                    Button("Close text preview") { reading = false }.buttonStyle(.ios(.secondary))
                }
            } else {
                Text(verbatim: String(text.prefix(1_200))).font(VaporFont.code(size)).lineLimit(lines)
            }
        }
    }
}
