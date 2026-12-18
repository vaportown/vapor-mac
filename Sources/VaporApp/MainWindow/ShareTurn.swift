// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import VaporMacCore
import VaporTabLink
import VaporUI

extension EnvironmentValues {
    @Entry var nearbyChapterSelection: NearbyChapterSelection?
    @Entry var latestSharedTurn: SessionChapters?
}

/// One displayed selection from the latest verified turn. A reply grant
/// never includes an attachment. An image grant never includes the reply.
struct TurnOffer: Sendable {
    enum Content: Sendable {
        case png(OriginalTurnRequest.Attachment, CGImage)
        case reply
    }

    let history: SessionChapters
    let original: OriginalTurnRequest
    let reply: OriginalTurnRequest.Reply
    let content: Content
    let turn: SessionChapters.Turn

    init?(history: SessionChapters, original: OriginalTurnRequest, reply: OriginalTurnRequest.Reply,
          content: Content) {
        guard history.source == .summaries, let turn = history.latestTurn, history.current?.last == turn.turn,
              SharedChapterHistory.permitsTurnSummary(turn.summary) else { return nil }
        switch content {
        case .png(let attachment, _):
            guard attachment.kind == "image", reply.contains(attachment, for: original) else { return nil }
        case .reply:
            guard (try? reply.originalText(for: original)) != nil else { return nil }
        }
        self.history = history
        self.original = original
        self.reply = reply
        self.content = content
        self.turn = turn
    }

    var selection: NearbyTurn.Selection {
        switch content {
        case .png(let attachment, _): .png(attachment)
        case .reply: .reply
        }
    }

    var text: String? {
        if case .reply = content { return reply.response }
        return nil
    }

    func reviewed() async throws -> Data {
        switch content {
        case .png(_, let image): try await Self.encode(image)
        case .reply: try reply.originalText(for: original)
        }
    }

    /// Encode the displayed pixels into a new, bounded bitmap. A local PNG
    /// can also contain comments, private metadata or an extra payload.
    @concurrent static func encode(_ image: CGImage) async throws -> Data {
        try Task.checkCancellation()
        let width = image.width, height = image.height
        let data = NSMutableData()
        guard (1...1600).contains(width), (1...1600).contains(height),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: width * 4, space: space,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let png = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileReadCorruptFile) }
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let snapshot = canvas.makeImage() else { throw CocoaError(.fileReadCorruptFile) }
        CGImageDestinationAddImage(png, snapshot, nil)
        guard CGImageDestinationFinalize(png) else { throw CocoaError(.fileWriteUnknown) }
        guard data.length <= NearbyFilePreview.blockSize else { throw CocoaError(.fileReadTooLarge) }
        return data as Data
    }

    @concurrent func reread() async throws -> Data {
        switch content {
        case .png(let attachment, _):
            guard case .image(let data) = try await OriginalReplyView.fetchAttachment(
                original, reply: reply, attachment: attachment
            ), case .image(let preview) = await NearbyFileDisplay.decode(data, format: .png)
            else { throw CocoaError(.fileReadCorruptFile) }
            return try await Self.encode(preview)
        case .reply:
            let fresh = try await OriginalReplyView.fetch(original)
            guard SessionIdentity.same(fresh.source_revision, reply.source_revision) else {
                throw CocoaError(.fileReadNoPermission)
            }
            return try fresh.originalText(for: original)
        }
    }
}

/// A distinct invitation for a single turn. It never attaches to a summary
/// reader or advertises Files, Links, prompts or decisions.
// spec[impl session.content.relay-opt-in] spec[impl session.live.revocation]
@MainActor @Observable final class TurnVisit {
    enum Phase {
        case idle, review, starting, code(CGImage), connected, unavailable, tooLarge
    }
    private(set) var phase = Phase.idle
    private(set) var attempt: UUID?
    private var generation: UInt64?
    private var host: NearbyHistoryHost?
    private var access: SharedChapterAccess?

    func review(_ generation: UInt64) {
        stop()
        self.generation = generation
        phase = .review
    }

    /// Reserve access synchronously in the button action. A slow encoder must
    /// never take the slot back from a later image or summary invitation.
    func allow(reserving reserve: (UInt64, @escaping () -> Void) throws -> SharedChapterAccess) {
        guard case .review = phase, let generation else { return }
        let visit = UUID()
        do {
            access = try reserve(generation) { [weak self] in
                if self?.attempt == visit { self?.stop() }
            }
            phase = .starting
            attempt = visit
        } catch {
            stop(.unavailable)
        }
    }

    func stop(_ next: Phase = .idle) {
        attempt = nil
        generation = nil
        phase = next
        let previous = host
        host = nil
        access?.revoke()
        access = nil
        previous?.close()
    }

    func start(_ visit: UUID, selection: NearbyChapterSelection, offer: TurnOffer) async {
        guard attempt == visit, case .starting = phase, let generation else { return }
        let store = selection.store
        do {
            let check: @MainActor @Sendable () throws -> TaskRecord = { [weak self] in
                try CloudHostLinker.requirePerson()
                guard let self, self.attempt == visit, let access = self.access,
                      store.chapterAccess === access, selection.model.chapterAccess === access
                else { throw CancellationError() }
                return try selection.selected(generation)
            }
            _ = try check()
            let reviewed = try await offer.reviewed()
            _ = try check()
            guard let token = store.cloudToken,
                  let owner = try await store.client.fetchCurrentDeviceUserId(token: token) else {
                throw CocoaError(.fileReadNoPermission)
            }
            let row = try check()
            guard let features = store.daemonFeatures else { throw CancellationError() }
            let source = try NearbyTurn.Source(visit: visit, owner: owner, row: row, features: features,
                history: offer.history, original: offer.original, reply: offer.reply, selection: offer.selection)
            let publisher = try await NearbyTurn.Publisher.approve(source, reviewed: reviewed) {
                _ = try check()
                guard let page = try await SessionChapterPanel.read(selection.request) else { throw CancellationError() }
                _ = try check()
                let reply = try await OriginalReplyView.fetch(offer.original)
                return try NearbyTurn.Source(visit: visit, owner: owner, row: check(), features: features,
                    history: page, original: offer.original, reply: reply, selection: offer.selection)
            } read: {
                _ = try check()
                guard let current = try await store.client.fetchCurrentDeviceUserId(token: token),
                      SessionIdentity.same(owner, current) else { throw CancellationError() }
                _ = try check()
                return try await offer.reread()
            }
            _ = try check()
            let close = { [weak self] in
                publisher.close()
                if self?.attempt == visit { self?.stop(.unavailable) }
            }
            let sharing = switch offer.content {
            case .png: try NearbyHistoryHost(turnPNGBinding: source.binding, onClose: close, read: publisher.reply)
            case .reply: try NearbyHistoryHost(turnReplyBinding: source.binding, onClose: close, read: publisher.reply)
            }
            guard let code = sharing.code, let picture = ShareChapterHistory.render(code) else {
                sharing.close()
                throw CocoaError(.fileReadUnknown)
            }
            sharing.onOpen = { [weak self] in
                if self?.attempt == visit { self?.phase = .connected }
            }
            host = sharing
            phase = .code(picture)
        } catch {
            if attempt == visit { stop((error as? CocoaError)?.code == .fileReadTooLarge ? .tooLarge : .unavailable) }
        }
    }
}

struct ShareTurn: View {
    let selection: NearbyChapterSelection
    let offer: TurnOffer
    @State private var visit = TurnVisit()

    var body: some View {
        TurnConsent(phase: visit.phase, turn: offer.turn.turn, summary: offer.turn.summary, original: offer.text,
                    review: { visit.review(selection.store.connectionGeneration) },
                    allow: {
                        visit.allow { generation, withdraw in
                            try CloudHostLinker.requirePerson()
                            _ = try selection.selected(generation)
                            return selection.replaceAccess(withdraw: withdraw)
                        }
                    }, stop: { visit.stop() })
            .task(id: visit.attempt) { [id = visit.attempt] in
                guard let id, id == visit.attempt, !Task.isCancelled else { return }
                await visit.start(id, selection: selection, offer: offer)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in visit.stop() }
            .onDisappear { visit.stop() }
    }
}

// spec[impl summary.media.context]
struct TurnConsent: View {
    let phase: TurnVisit.Phase
    let turn: Int
    let summary: String
    var original: String?
    let review, allow, stop: @MainActor () -> Void

    private var isReply: Bool { original != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            switch phase {
            case .idle, .unavailable:
                if case .unavailable = phase {
                    Text("Sharing ended. Check the latest turn and sign in to the same vapor.town account on both devices, then try again.")
                }
                Button(isReply ? "Share original reply with iPhone…" : "Share image with iPhone…", action: review)
                    .accessibilityIdentifier(isReply ? "vapor.turnReply.review" : "vapor.turnImage.review")
            case .tooLarge:
                Text("This preview exceeds the 256 KiB limit. Try a smaller image.")
            case .review:
                Text(isReply ? "Turn \(turn) · Original reply and summary" : "Turn \(turn) · PNG preview and summary")
                    .font(VaporFont.bold(12))
                Text(verbatim: summary).foregroundStyle(VaporTheme.inkMuted)
                if let original {
                    Text("Review the full reply, including any links, paths, or quoted text. Attachments stay on this Mac.")
                    let literal = Text(verbatim: VaporMarkdown.visibleSource(original)).font(VaporFont.code(12))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("vapor.turnReply.source")
                    ViewThatFits(in: .vertical) {
                        literal
                        VaporSmoothScrollView { literal }
                    }
                    .frame(maxHeight: 124)
                    .padding(8)
                    .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 6))
                }
                Text("One iPhone on your vapor.town account can open this once over Wi-Fi. Sharing replaces the previous code and ends two minutes after this code appears. Leaving this view or switching apps ends sharing sooner.")
                Button("Allow and show code", action: allow)
                    .accessibilityIdentifier(isReply ? "vapor.turnReply.allow" : "vapor.turnImage.allow")
                Button("Cancel", action: stop)
                    .accessibilityIdentifier(isReply ? "vapor.turnReply.cancel" : "vapor.turnImage.cancel")
            case .starting:
                Text(isReply ? "Checking this reply…" : "Checking this image…")
                Button("Cancel", action: stop)
            case .code(let image):
                Text(isReply ? "On iPhone, open this session and tap Scan original reply." :
                    "On iPhone, open this session and tap Scan turn image.")
                Image(decorative: image, scale: 1)
                    .interpolation(.none).resizable().scaledToFit().frame(maxWidth: 180)
                    .padding(16).background(.white).accessibilityLabel(isReply ? "One-time reply code" : "One-time image code")
                stopButton
            case .connected:
                Text(isReply ? "Sharing the original reply and summary for turn \(turn)" : "Sharing turn \(turn) and its PNG preview")
                stopButton
            }
        }
        .font(VaporFont.reading(12))
        .foregroundStyle(VaporTheme.ink)
        .fixedSize(horizontal: false, vertical: true)
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
        .privacySensitive()
    }

    private var stopButton: some View {
        Button("Stop sharing", action: stop).accessibilityIdentifier(isReply ? "vapor.turnReply.stop" : "vapor.turnImage.stop")
    }
}
