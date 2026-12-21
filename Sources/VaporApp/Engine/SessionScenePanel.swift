// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Observation
import SwiftUI
import VaporMacCore
import VaporUI

/// The ordinary session is a live scene. Rich history, corrective controls,
/// pending decisions and embedded apps still use the complete record.
struct SessionScenePanel: View {
    let task: TaskRecord
    let store: PoolStore
    let model: MainWindowModel

    enum Route { case conversation, controls, history }
    @State private var route = Route.conversation
    var support = SessionSceneSupport()
    @Environment(\.openURL) private var openURL
    @Environment(VaporOverlayCoordinator.self) private var overlays: VaporOverlayCoordinator?

    var body: some View {
        if route == .conversation, !task.needsYou, !model.sessionsCovered, !model.compatibilityFixture,
           support.permits(store) {
            SessionSurface {
                SessionReaderDriver(store: store, model: model)
            } update: { owner in
                owner.links(overlays, openURL: openURL)
                owner.show(task.hostIdentity) { destination in
                    guard model.panelSelection == task.hostIdentity else { return }
                    route = destination
                }
            }
            .privacySensitive()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .sessionRequestUpdates(store, visible: store.isMainWindowOpen)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                if route == .history && !task.needsYou {
                    Button("Back to chat") { route = .conversation }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                        .accessibilityIdentifier("vapor.reader.back")
                        .padding(.horizontal, MainWindowMetrics.detailPadding)
                        .padding(.vertical, 8)
                    VaporHairline(subtle: true)
                }
                SessionDetailView(task: task, store: store, model: model, showDetails: route == .history)
            }
        }
    }
}

@MainActor
final class SessionReaderDriver: SessionSurfaceDriver {
    private var session: String?
    private var route: ((SessionScenePanel.Route) -> Void)?
    private var offer: SessionBindings.RefreshKey?
    private var read: Task<Void, Never>?
    private var dirty = true
    private var generation: UInt64 = 0
    private weak var overlays: VaporOverlayCoordinator?
    private var openURL: OpenURLAction?
    private var review: SessionLinkReview?

    func links(_ overlays: VaporOverlayCoordinator?, openURL: OpenURLAction) {
        if self.overlays !== overlays { dismissReview() }
        self.overlays = overlays
        self.openURL = openURL
    }

    private func dismissReview() {
        review?.dismiss()
        review = nil
    }

    override func attach(_ view: VaporSceneView) {
        super.attach(view)
        view.permitsCopy = { [weak self] passage in self?.bindings.permits(passage) == true }
        view.cancelReview = { [weak self] in self?.dismissReview() }
    }

    func show(_ id: String, route: @escaping (SessionScenePanel.Route) -> Void) {
        guard session == nil || session == id else { return }
        if session == nil {
            session = id
            model.observeReaderMount?(self, id)
            // The panel already has a destination at mount. Let the host
            // check it while the window lays out, so a fast response can
            // supply the first frame. The frame never waits on a slow host.
            if model.panelSelection == id { updateOffer(bindings.refreshKey()) }
        }
        self.route = route
        view?.setAccessibilityIdentifier("vapor.panel.body")
        view?.setAccessibilityLabel("Conversation")
        view?.requestFrame()
    }

    override func detach() {
        dismissReview()
        overlays = nil
        openURL = nil
        view?.permitsCopy = nil
        view?.cancelReview = nil
        generation &+= 1
        read?.cancel()
        read = nil
        offer = nil
        route = nil
        session = nil
        dirty = true
        super.detach()
    }

    private func project() -> VaporScene.Reader? {
        guard let session, model.panelSelection == session, var current = bindings.reader(),
              current.id == session else { return nil }
        current.hasWindowHeader = true
        return current
    }

    private func updateOffer(_ key: SessionBindings.RefreshKey?) {
        guard offer != key else { return }
        read?.cancel()
        read = nil
        offer = key
        guard let key else { return }
        read = Task { [weak self] in
            guard let self, !Task.isCancelled, offer == key else { return }
            guard model.panelSelection == session, bindings.refreshKey() == key else {
                // A cursor move can interrupt the read before the first
                // observation. Leave the next visit free to try again.
                offer = nil
                dirty = true
                view?.requestFrame()
                return
            }
            await bindings.refresh { [weak self] in
                // Queue is usable even while the host checks for a newer
                // prompt. Give the first editor the same entry frame as a
                // newly visible row. Typing stays on the display clock.
                guard let self, !Task.isCancelled, self.offer == key,
                      let session = self.session, self.model.panelSelection == session,
                      let view = self.view, view.editor == nil,
                      view.window != nil, !view.bounds.isEmpty else { return }
                self.dirty = true
                view.requestFrame(entering: true)
            }
            guard !Task.isCancelled, offer == key else { return }
            dirty = true
            view?.requestFrame()
        }
    }

    /// Each observation is consumed once. Ten upstream changes before the
    /// display callback still produce a single layout and one transaction.
    private func observe() {
        dirty = false
        generation &+= 1
        let stamp = generation
        let (reader, key) = withObservationTracking {
            // Return can target the conversation that is already open.
            // A paused clock must wake even when the content is unchanged.
            _ = model.panelFocusRequest
            let reader = project()
            return (reader, reader == nil ? nil : bindings.refreshKey())
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == stamp else { return }
                self.dirty = true
                self.view?.requestFrame()
            }
        }
        engine.show(reader)
        updateOffer(key)
    }

    override func tick() {
        guard let view, let session, let route else { return }
        if dirty { observe() }
        // Never keep a frame from a prior host on screen while the window
        // switches from a plain conversation to approval or recovery.
        guard engine.reader?.id == session, model.panelSelection == session else {
            view.reset()
            if model.panelSelection == session && model.selection == session { route(.controls) }
            return
        }
        engine.resize(view.bounds.size, surface: .reader)
        paint()
        if review?.current == false { dismissReview() }
        if model.panelFocusRequest == .session(session), let window = view.window,
           window.makeFirstResponder(view) {
            model.panelFocusRequest = nil
        }
    }

    override func receive(_ event: VaporScene.Input) {
        guard let view, route != nil, review?.intercepts(event) != true else { return }
        let command = engine.input(event)
        switch command {
        case .moveOutside(let backwards):
            view.moveOutside(backwards: backwards)
        case .review(let target):
            guard let overlays, let openURL, review?.current != true else { return }
            dismissReview()
            review = SessionLinkReview.present(target, in: view, bindings: bindings, overlays: overlays, open: openURL)
        case .edit(let reader, let text):
            if !bindings.edit(reader, text: text), case .draft(let target, _, _) = event {
                view.rejectDraft(target)
            }
            // A second edit or Return can arrive before the next display
            // callback. Adopt the accepted bytes and edit serial immediately.
            engine.show(project())
            dirty = true
        case .submit(let reader):
            if let editor = view.editor, let composer = reader.composer,
               editor.target.epoch == composer.epoch, editor.target.session == reader.id,
               editor.containsCommittedText(composer.draft) {
                if !bindings.submit(reader) { engine.refused(reader) }
            } else {
                engine.refused(reader)
            }
            dirty = true
        case .inspect(let reader), .close(let reader):
            guard let current = project(), reader.id == current.id, reader.epoch == current.epoch else {
                dirty = true
                view.requestFrame()
                return
            }
            if case .inspect = command {
                route?(.history)
            } else {
                model.request(.list(clearSelection: true), store: store)
            }
        case nil:
            if case .draft(let target, let text, _) = event,
               engine.reader?.composer?.epoch != target.epoch ||
               !(engine.reader?.composer?.draft ?? "").utf8.elementsEqual(text.utf8) {
                view.rejectDraft(target)
                dirty = true
            }
        default: break
        }
        if dirty || engine.needsFrame { view.requestFrame() }
    }
}
