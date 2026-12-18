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
    @Entry var latestImagePage: SessionChapters?
}

/// Only a verified image that the person is looking at can be offered.
/// The caption, paths, original reply and earlier turns stay on the Mac.
struct TurnImageOffer: Sendable {
    let history: SessionChapters
    let original: OriginalTurnRequest
    let reply: OriginalTurnRequest.Reply
    let attachment: OriginalTurnRequest.Attachment
    let image: CGImage
    let turn: SessionChapters.Turn

    init?(history: SessionChapters, original: OriginalTurnRequest, reply: OriginalTurnRequest.Reply,
          attachment: OriginalTurnRequest.Attachment, image: CGImage) {
        guard history.source == .summaries, let turn = history.latestTurn, history.current?.last == turn.turn,
              SharedChapterHistory.permitsTurnSummary(turn.summary), attachment.kind == "image",
              reply.contains(attachment, for: original) else { return nil }
        self.history = history
        self.original = original
        self.reply = reply
        self.attachment = attachment
        self.image = image
        self.turn = turn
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
        guard case .image(let data) = try await OriginalReplyView.fetchAttachment(
            original, reply: reply, attachment: attachment
        ), case .image(let preview) = await NearbyFileDisplay.decode(data, format: .png)
        else { throw CocoaError(.fileReadCorruptFile) }
        return try await Self.encode(preview)
    }
}

/// A distinct invitation for a single turn. It never attaches to a summary
/// reader or advertises Files, Links, prompts or decisions.
// spec[impl session.content.relay-opt-in] spec[impl session.live.revocation]
@MainActor @Observable final class TurnImageVisit {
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

    func start(_ visit: UUID, selection: NearbyChapterSelection, offer: TurnImageOffer) async {
        guard attempt == visit, case .starting = phase, let generation else { return }
        let store = selection.store
        do {
            try CloudHostLinker.requirePerson()
            let check: @MainActor @Sendable () throws -> TaskRecord = { [weak self] in
                guard let self, self.attempt == visit, let access = self.access,
                      store.chapterAccess === access, selection.model.chapterAccess === access
                else { throw CancellationError() }
                return try selection.selected(generation)
            }
            _ = try check()
            let png = try await TurnImageOffer.encode(offer.image)
            _ = try check()
            guard let token = store.cloudToken,
                  let owner = try await store.client.fetchCurrentDeviceUserId(token: token) else {
                throw CocoaError(.fileReadNoPermission)
            }
            let row = try check()
            guard let features = store.daemonFeatures else { throw CancellationError() }
            let source = try NearbyTurnImage.Source(visit: visit, owner: owner, row: row, features: features,
                history: offer.history, original: offer.original, reply: offer.reply, attachment: offer.attachment)
            let publisher = try await NearbyTurnImage.Publisher.approve(source, png: png) {
                _ = try check()
                guard let page = try await SessionChapterPanel.read(selection.request) else { throw CancellationError() }
                _ = try check()
                let reply = try await OriginalReplyView.fetch(offer.original)
                return try NearbyTurnImage.Source(visit: visit, owner: owner, row: check(), features: features,
                    history: page, original: offer.original, reply: reply, attachment: offer.attachment)
            } read: {
                _ = try check()
                guard let current = try await store.client.fetchCurrentDeviceUserId(token: token),
                      SessionIdentity.same(owner, current) else { throw CancellationError() }
                _ = try check()
                return try await offer.reread()
            }
            _ = try check()
            let sharing = try NearbyHistoryHost(turnPNGBinding: source.binding, onClose: { [weak self] in
                publisher.close()
                if self?.attempt == visit { self?.stop(.unavailable) }
            }, read: publisher.reply)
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

struct ShareTurnImage: View {
    let selection: NearbyChapterSelection
    let offer: TurnImageOffer
    @State private var visit = TurnImageVisit()

    var body: some View {
        TurnImageConsent(phase: visit.phase, turn: offer.turn.turn, summary: offer.turn.summary,
                         review: { visit.review(selection.store.connectionGeneration) },
                         allow: {
                             visit.allow { generation, withdraw in
                                 try CloudHostLinker.requirePerson()
                                 _ = try selection.selected(generation)
                                 return selection.replaceAccess(withdraw: withdraw)
                             }
                         }, stop: { visit.stop() })
            .task(id: visit.attempt) {
                guard let id = visit.attempt else { return }
                await visit.start(id, selection: selection, offer: offer)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in visit.stop() }
            .onDisappear { visit.stop() }
    }
}

// spec[impl summary.media.context]
struct TurnImageConsent: View {
    let phase: TurnImageVisit.Phase
    let turn: Int
    let summary: String
    let review, allow, stop: @MainActor () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            switch phase {
            case .idle, .unavailable:
                if case .unavailable = phase {
                    Text("Sharing ended. Check the latest turn and sign in to the same vapor.town account on both devices, then try again.")
                }
                Button("Share image with iPhone…", action: review)
                    .accessibilityIdentifier("vapor.turnImage.review")
            case .tooLarge:
                Text("This preview exceeds the 256 KiB limit. Try a smaller image.")
            case .review:
                Text("Turn \(turn) · PNG preview and summary").font(VaporFont.bold(12))
                Text(verbatim: summary).foregroundStyle(VaporTheme.inkMuted)
                Text("One iPhone signed in to your vapor.town account can open this preview once over Wi-Fi. Sharing lasts up to two minutes, including after scanning. It replaces nearby summary sharing. Leaving this preview or switching apps ends sharing.")
                Button("Allow and show code", action: allow)
                    .accessibilityIdentifier("vapor.turnImage.allow")
                Button("Cancel", action: stop).accessibilityIdentifier("vapor.turnImage.cancel")
            case .starting:
                Text("Checking this image…")
                Button("Cancel", action: stop)
            case .code(let image):
                Text("On iPhone, open this session and tap Scan turn image.")
                Image(decorative: image, scale: 1)
                    .interpolation(.none).resizable().scaledToFit().frame(maxWidth: 180)
                    .padding(16).background(.white).accessibilityLabel("One-time image code")
                stopButton
            case .connected:
                Text("Sharing turn \(turn) and its PNG preview")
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
        Button("Stop sharing", action: stop).accessibilityIdentifier("vapor.turnImage.stop")
    }
}
