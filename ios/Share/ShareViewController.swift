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

    func load(_ providers: [NSItemProvider]) async {
        guard !providers.isEmpty, providers.count <= 16 else { error = "Choose up to 16 text selections or links."; return }
        do {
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
        } catch { self.error = "Vapor could not read this selection. Share text or a web link." }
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
            try inbox.stage(selection.body, kind: selection.kind)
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
            Text("Share to Vapor").font(.title2)
            if let excerpt = model.excerpt {
                Text(verbatim: excerpt).lineLimit(8).frame(maxWidth: .infinity, alignment: .leading)
                Text("Open a prompt in Vapor to review and add this selection.").font(.footnote).foregroundStyle(.secondary)
            } else if model.error == nil { ProgressView() }
            if let error = model.error { Text(error).accessibilityAddTraits(.isStaticText) }
            HStack {
                Button("Cancel", action: cancel).frame(minHeight: 44)
                    .accessibilityIdentifier("vapor.share.cancel")
                Spacer()
                Button("Save to Vapor", action: save).buttonStyle(.borderedProminent)
                    .frame(minHeight: 44).disabled(model.excerpt == nil || model.saved)
                    .accessibilityIdentifier("vapor.share.save")
            }
        }
        .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
