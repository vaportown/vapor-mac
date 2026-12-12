// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Observation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor
final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        preferredContentSize = CGSize(width: 400, height: 320)
        let model = ShareSelection()
        let host = UIHostingController(rootView: ShareReview(model: model, cancel: { [weak self] in
            self?.extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
        }, save: { [weak self] in
            guard model.save() else { return }
            self?.extensionContext?.completeRequest(returningItems: nil)
        }))
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
        let items = (extensionContext?.inputItems as? [NSExtensionItem])?.flatMap { $0.attachments ?? [] } ?? []
        Task { await model.load(items) }
    }
}

@Observable @MainActor
private final class ShareSelection {
    var excerpt: String?
    var error: String?
    private(set) var saved = false
    private var selection: (body: String, kind: PromptShareInbox.Kind)?
    private(set) var capture: ReviewedCapture?

    func load(_ providers: [NSItemProvider]) async {
        guard !providers.isEmpty, providers.count <= 16 else { error = "Choose up to 16 text selections or links."; return }
        do {
            if providers.count == 1, let provider = providers.first,
               let type = [UTType.image, .pdf].first(where: { provider.hasItemConformingToTypeIdentifier($0.identifier) }) {
                let copy: ReviewedCapture = try await withCheckedThrowingContinuation { result in
                    provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
                        do {
                            guard let url else { throw PromptShareInbox.InboxError.invalidItem }
                            let capture = try CaptureImport.file(url)
                            guard capture.kind == (type == .pdf ? .pdf : .jpeg) else { throw PromptShareInbox.InboxError.invalidItem }
                            result.resume(returning: capture)
                        } catch { result.resume(throwing: error) }
                    }
                }
                capture = copy
                selection = ("", .attachment)
                excerpt = copy.kind == .jpeg ? "JPEG copy without original metadata." : "Full PDF including its metadata."
                return
            }
            var parts: [String] = []
            var bytes = 0
            var isLink = false
            for provider in providers {
                let link = provider.hasItemConformingToTypeIdentifier(UTType.url.identifier)
                guard link || provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) else {
                    throw PromptShareInbox.InboxError.invalidItem
                }
                let value = try await Self.item(provider, link: link)
                guard !value.isEmpty else { throw PromptShareInbox.InboxError.invalidItem }
                bytes += value.utf8.count + (parts.isEmpty ? 0 : 2)
                guard bytes <= PromptShareInbox.maxTextBytes else { throw PromptShareInbox.InboxError.tooLarge }
                parts.append(value)
                isLink = link
            }
            let body = parts.joined(separator: "\n\n")
            selection = (body, parts.count == 1 && isLink ? .link : .text)
            excerpt = String(body.prefix(1200))
        } catch PromptShareInbox.InboxError.tooLarge {
            error = "The shared text exceeds 4 MiB. Choose a smaller selection."
        } catch { self.error = "Share text, a link, one photo up to 24 MiB, or one unlocked PDF up to 256 KiB." }
    }

    private static func item(_ provider: NSItemProvider, link: Bool) async throws -> String {
        let type = link ? UTType.url : .plainText
        return try await withCheckedThrowingContinuation { result in
            provider.loadItem(forTypeIdentifier: type.identifier, options: nil) { raw, error in
                if let error { result.resume(throwing: error); return }
                let data = raw as? Data
                if let data, data.count > PromptShareInbox.maxTextBytes {
                    result.resume(throwing: PromptShareInbox.InboxError.tooLarge); return
                }
                if link {
                    let url = (raw as? URL) ?? (raw as? String).flatMap(URL.init(string:))
                        ?? data.flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                    if let url, ["https", "http"].contains(url.scheme?.lowercased()), url.host != nil {
                        result.resume(returning: url.absoluteString); return
                    }
                } else if let text = (raw as? String) ?? (raw as? NSAttributedString)?.string
                    ?? data.flatMap({ String(data: $0, encoding: .utf8) }) {
                    result.resume(returning: text); return
                }
                result.resume(throwing: PromptShareInbox.InboxError.invalidItem)
            }
        }
    }

    func save() -> Bool {
        guard let selection, !saved else { return false }
        do {
            guard let inbox = PromptShareInbox.device else { throw PromptShareInbox.InboxError.unavailable }
            try inbox.stage(selection.body, kind: selection.kind, capture: capture)
            saved = true
            return true
        } catch { self.error = "Could not save this selection on the device. Try again."; return false }
    }
}

private struct ShareReview: View {
    let model: ShareSelection
    let cancel: () -> Void
    let save: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Share to Vapor").font(.title2)
                    if let excerpt = model.excerpt {
                        if let file = model.capture, file.kind == .jpeg, let image = UIImage(data: file.data) {
                            Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 180)
                                .accessibilityLabel("Photo preview")
                        }
                        Text(verbatim: excerpt).frame(maxWidth: .infinity, alignment: .leading)
                        Text("Open a prompt in Vapor to review and add this selection.")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else if model.error == nil { ProgressView() }
                    if let error = model.error { Text(error).accessibilityAddTraits(.isStaticText) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Button(action: cancel) {
                    Text("Cancel").frame(minWidth: 52, minHeight: 44).contentShape(Rectangle())
                }
                    .accessibilityIdentifier("vapor.share.cancel")
                Spacer()
                Button(action: save) { Text("Save to Vapor").frame(minHeight: 44) }
                    .buttonStyle(.borderedProminent).disabled(model.excerpt == nil || model.saved)
                    .accessibilityIdentifier("vapor.share.save")
            }
        }
        .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
