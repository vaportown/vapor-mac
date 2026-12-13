// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation
import VaporMacCore

public typealias ScopedFuelOpener = @Sendable (URL) async throws -> ScopedFuelReader

/// Keep each reader with its own chart and receipts. A file selection is provisional
/// until both the opener and the first read succeed in the same visible view.
@MainActor @Observable
final class ScopedFuelFileState {
    private struct SourceFile { let url: URL; let id = UUID() }
    private var file: SourceFile?
    private(set) var reader: ScopedFuelReader?
    private(set) var display = ScopedFuelDisplay()
    private(set) var sourceError = false
    var refresh = UUID()
    var offset = 0
    var project = ""
    var comment = ""
    @ObservationIgnored var work: Task<Void, Never>?
    @ObservationIgnored private var firstRead: UUID?

    init(reader: ScopedFuelReader?) { self.reader = reader }

    var fileID: UUID? { file?.id }
    var needsRead: Bool { firstRead != refresh || display.series == nil }

    func choose(_ url: URL) {
        guard display.canChangeFile else { return }
        file = SourceFile(url: url)
        sourceError = false
    }

    func openFile(using open: ScopedFuelOpener?) async {
        guard !Task.isCancelled, let current = file, let open else { return }
        defer { if file?.id == current.id { file = nil } }
        do {
            let candidate = try await open(current.url)
            guard !Task.isCancelled, file?.id == current.id else { return }
            guard display.canChangeFile else { sourceError = true; return }
            let next = ScopedFuelDisplay()
            await next.read(candidate)
            guard !Task.isCancelled, file?.id == current.id else { return }
            // A save may have started on the active chart during either await.
            guard next.phase == .ready, display.canChangeFile else { sourceError = true; return }
            stop()
            project = ""
            offset = 0
            reader = candidate
            display = next
            refresh = UUID()
            firstRead = refresh
        } catch {
            if !Task.isCancelled, file?.id == current.id { sourceError = true }
        }
    }

    func stop() {
        file = nil
        work?.cancel()
        work = nil
        display.stop()
        comment = ""
    }
}

@MainActor @Observable
final class ScopedFuelDisplay {
    enum Phase: Equatable { case loading, ready, unavailable }
    enum SaveState: Equatable { case idle, preparing, review, saving, uncertain, checking, saved, unavailable }
    struct Reference: Equatable { let id: String; let revision: String }
    private(set) var phase: Phase = .loading
    private(set) var series: ScopedFuelSeries?
    private(set) var selection: Reference?
    private(set) var saveState: SaveState = .idle
    private(set) var review: ScopedFuelField.Selection?
    @ObservationIgnored private var source: ScopedFuelSource?
    @ObservationIgnored private var preview: ScopedFuelField.Preview?
    @ObservationIgnored private var writeGeneration = UUID()
    @ObservationIgnored private var readGeneration = UUID()

    var selectedPoint: ScopedFuelSeries.Mark? {
        series?.marks.first { $0.id == selection?.id && $0.revision == selection?.revision }
    }

    /// The old frame is hidden until its source is read again. A save initiated with
    /// an uncertain outcome keeps only its existing request key for explicit status.
    func read(_ reader: ScopedFuelReader, backgroundRefresh: Bool = false) async {
        let token = UUID()
        readGeneration = token
        if source != reader.source {
            selection = nil
            clearPreview()
            // A receipt from another host cannot be checked through this reader.
            outstanding = nil
            saveState = .idle
            source = reader.source
            series = nil
        }
        if !backgroundRefresh || series == nil {
            series = nil
            phase = .loading
        }
        do {
            let bytes = try await reader.read()
            guard !Task.isCancelled, readGeneration == token else { return }
            let next = try ScopedFuelSeries(canonical: bytes)
            series = next
            phase = .ready
            if selection != nil && selectedPoint == nil {
                selection = nil
                clearPreview()
            }
        } catch {
            if readGeneration == token && !Task.isCancelled {
                series = nil
                phase = .unavailable
                selection = nil
                clearPreview()
            }
        }
    }

    func stop() {
        readGeneration = UUID()
        phase = .unavailable
        series = nil
        selection = nil
        clearPreview()
    }

    func select(_ point: ScopedFuelSeries.Mark) {
        guard series?.marks.contains(point) == true else { return }
        let next = Reference(id: point.id, revision: point.revision)
        if selection != next {
            clearPreview()
            selection = next
        }
    }

    func clearPreview() {
        // A request that already reached the actor may have committed even if its
        // source disappeared. Preserve just the key, never a stale label or comment.
        writeGeneration = UUID()
        review = nil
        preview = nil
        saveState = outstanding == nil ? .idle : .uncertain
    }

    private var outstanding: (host: String, request: String)?
    var canChangeFile: Bool { outstanding == nil && delivery == nil }

    func prepare(field: ScopedFuelField, source: ScopedFuelSource, project: String, comment: String,
                 instance: UUID, layoutRevision: UInt64) async {
        guard !Task.isCancelled, source == self.source, saveState != .preparing, outstanding == nil, let point = selectedPoint,
              let item = ScopedFuelField.Selection(source: source, point: point, project: project,
                                                  comment: comment, instance: instance, layoutRevision: layoutRevision)
        else { return }
        clearPreview()
        let token = writeGeneration
        saveState = .preparing
        do {
            let result = try await field.prepare(item)
            guard token == writeGeneration else { return }
            guard !Task.isCancelled else { clearPreview(); return }
            guard selectedPoint == point, result.request_id == item.request_id, result.matches(point) else {
                clearPreview()
                saveState = .unavailable
                return
            }
            review = item
            preview = result
            saveState = .review
        } catch {
            if token == writeGeneration { saveState = Task.isCancelled ? .idle : .unavailable }
        }
    }

    func save(field: ScopedFuelField, requestID: String) async {
        guard !Task.isCancelled, saveState == .review, let preview, let review, let point = selectedPoint,
              requestID == review.request_id, preview.request_id == requestID, preview.matches(point) else { return }
        let token = writeGeneration
        outstanding = (review.source.host_id, review.request_id)
        saveState = .saving
        do {
            let result = try await field.save(review, preview: preview)
            guard token == writeGeneration else { return }
            guard !Task.isCancelled else { clearPreview(); return }
            finish(result)
        } catch {
            if token == writeGeneration { clearPreview() }
        }
    }

    func check(field: ScopedFuelField) async {
        guard !Task.isCancelled, saveState == .uncertain, let outstanding else { return }
        let token = writeGeneration
        saveState = .checking
        do {
            let result = try await field.status(host: outstanding.host, request: outstanding.request)
            guard token == writeGeneration else { return }
            guard !Task.isCancelled else { clearPreview(); return }
            finish(result)
        } catch {
            if token == writeGeneration { saveState = .uncertain }
        }
    }

    private func finish(_ result: ScopedFuelField.State) {
        // A status read can overtake a save. A prepared receipt permits only
        // another status read until the host returns a final answer.
        if result == .prepared {
            clearPreview()
            return
        }
        outstanding = nil
        clearPreview()
        saveState = result == .saved ? .saved : .unavailable
    }

    // The chart owns a submitted receipt. Selecting a different point or losing
    // access to the series tears down the preview, never the status lookup.
    struct Delivery {
        let receipt: ScopedFuelDisclosure.Receipt
        let mountID: UUID
        var outcome: ScopedFuelDisclosure.Confirmation?
    }
    enum Decision { case send(ScopedFuelDisclosure.Preview), cancel }
    private(set) var delivery: Delivery?

    @discardableResult
    func submit(_ decision: Decision, request: ScopedFuelDisclosure.Request,
                through access: ScopedFuelDisclosure) -> Task<Void, Never>? {
        guard delivery == nil, let source, let selectedPoint, request.matches(source: source, point: selectedPoint) else {
            return nil
        }
        if case .send(let preview) = decision, preview.request_id != request.id { return nil }
        let receipt = request.receipt
        delivery = Delivery(receipt: receipt, mountID: access.mountID)
        return Task { [weak self] in
            let outcome: ScopedFuelDisclosure.Confirmation
            switch decision {
            case .send(let preview):
                outcome = await access.confirm(request, preview: preview)
            case .cancel:
                do { outcome = .received(try await access.cancel(request)) }
                catch { outcome = .unconfirmed }
            }
            guard self?.delivery?.receipt == receipt else { return }
            self?.delivery?.outcome = outcome
        }
    }

    @discardableResult
    func check(_ receipt: ScopedFuelDisclosure.Receipt, through access: ScopedFuelDisclosure) -> Task<Void, Never>? {
        guard delivery?.receipt == receipt, delivery?.mountID == access.mountID, delivery?.outcome != nil else { return nil }
        delivery?.outcome = nil
        return Task { [weak self] in
            let result = try? await access.status(receipt)
            guard self?.delivery?.receipt == receipt else { return }
            self?.delivery?.outcome = result.map(ScopedFuelDisclosure.Confirmation.received) ?? .unconfirmed
        }
    }

    func dismiss(_ receipt: ScopedFuelDisclosure.Receipt) {
        guard delivery?.receipt == receipt, delivery?.outcome != nil else { return }
        delivery = nil
    }
}
