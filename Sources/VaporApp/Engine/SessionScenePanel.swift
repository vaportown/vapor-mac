// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Observation
import SwiftUI
import VaporMacCore
import VaporUI

/// The settings form can outlive the scene that opened it. A wrapper may
/// reattach to another conversation without changing the selected row.
struct SessionSummaryReview: Equatable {
    private let connection: AutomaticSummarySettings.Connection
    private let selection: SessionSummaryRequest.Selection
    private let access: UInt64
    private let window: UInt64
    private let panel: UInt64

    // Keep changing turn information out of the visit identity. A new reply
    // can update the notice without restarting the form or its policy read.
    @MainActor func context(for task: TaskRecord, store: PoolStore) -> SessionSummaryContext? {
        guard store.canReadLocalChapters, connection == AutomaticSummarySettings.Connection.current(store),
              access == store.sessionApprovalRevision, window == store.windowToolVisit,
              let features = store.daemonFeatures, selection.canReadBatch(on: features),
              selection == SessionSummaryRequest.Selection(task, host: connection.name) else { return nil }
        return SessionSummaryContext(store.summaries.summary(task))
    }

    // spec[impl summary.reader.recovery] spec[impl ui.focus.navigation]
    @MainActor func openPrompt(from route: SessionScenePanel.Route, visit: UUID,
                               task: TaskRecord, store: PoolStore, model: MainWindowModel) {
        guard route == .summaries(self, visit: visit), Self.current(store, model) == self,
              model.showsPanel(compact: model.compactLayout, store: store),
              context(for: task, store: store)?.suggestsNewPrompt == true,
              !store.isPopoverOpen, let features = store.daemonFeatures,
              features.features.contains(DaemonCapabilitySet.automaticSummaries),
              features.features.contains(DaemonCapabilitySet.summarySelection) else { return }
        model.request(.pane(.newSession), store: store)
    }

    // Look only for the selected session's saved result. This uses the
    // History reader's one-row read, independent of the settings client.
    // spec[impl summary.reader.recovery] spec[impl session.live.revocation]
    @MainActor func savedSummary(for task: TaskRecord, store: PoolStore, model: MainWindowModel,
                                 while reviewing: @escaping @MainActor () -> Bool) -> SessionSummaryCache.ReaderCheck? {
        guard context(for: task, store: store) != nil else { return nil }
        let check = store.summaries.readerCheck(for: task, active: true) {
            reviewing() && Self.current(store, model) == self &&
                model.showsPanel(compact: model.compactLayout, store: store) &&
                store.sessionsCurrent && !store.selectionNeedsSessionList &&
                self.context(for: task, store: store) != nil
        }
        return check.checkingSummary || check.retry != nil ? check : nil
    }

    @MainActor static func offered(_ task: TaskRecord, store: PoolStore, summary: SessionSummary?) -> Bool {
        store.isMainWindowOpen && SessionSummarySetup.offered(provider: task.provider, host: task.hostId,
            localHost: store.confirmedApprovalHost, summary: summary) &&
            CompanionMacChoices(store.gridPresentation).permitsMissionSession(task.hostId)
    }

    @MainActor static func current(_ store: PoolStore, _ model: MainWindowModel) -> Self? {
        guard model.pane == .sessions, !model.sessionsCovered, model.workspaceConnected(store),
              !store.gridPresentation.subscriptionRequired, store.wakeHosts == nil,
              let id = model.panelSelection, model.selection == id, model.gridDocument(store)[id] != nil,
              let connection = AutomaticSummarySettings.Connection.current(store) else { return nil }
        var rows = store.gridPresentation.tasks.lazy.filter { $0.hostIdentity == id }.makeIterator()
        guard let task = rows.next(), rows.next() == nil, !task.needsYou, !store.pendingDispatches.hides(task),
              let selection = SessionSummaryRequest.Selection(task, host: connection.name),
              offered(task, store: store, summary: store.summaries.summary(task)) else { return nil }
        return Self(connection: connection, selection: selection,
                    access: store.sessionApprovalRevision, window: store.windowToolVisit, panel: model.forumImageVisit)
    }
}

/// The ordinary session is a live scene. Rich history, corrective controls,
/// pending decisions and embedded apps still use the complete record.
struct SessionScenePanel: View {
    let task: TaskRecord
    let store: PoolStore
    let model: MainWindowModel

    enum Route: Equatable {
        case conversation, controls, history
        // Back to chat and a second press can reopen the same selected row.
        case summaries(SessionSummaryReview, visit: UUID = UUID())

        var review: SessionSummaryReview? {
            if case let .summaries(value, _) = self { return value }
            return nil
        }
    }
    @State private var route = Route.conversation
    @FocusState private var reviewFocused: Bool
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
            .modifier(SessionReaderSlots(task: task, store: store, model: model))
        } else {
            VStack(alignment: .leading, spacing: 0) {
                if (route == .history || route.review != nil) && !task.needsYou {
                    Button("Back to chat") { route = .conversation }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                        .accessibilityIdentifier("vapor.reader.back")
                        .padding(.horizontal, MainWindowMetrics.detailPadding)
                        .padding(.vertical, 8)
                    VaporHairline(subtle: true)
                }
                if case let .summaries(review, visit) = route, !task.needsYou {
                    VaporSmoothScrollView(keepsTopVisible: true) {
                        AutomaticSummarySettings(store: store, sessionProvider: task.provider, reviewingSession: {
                            route == .summaries(review, visit: visit) && SessionSummaryReview.current(store, model) == review
                        }, sessionContext: review.context(for: task, store: store),
                           sessionCheck: review.savedSummary(for: task, store: store, model: model) {
                            route == .summaries(review, visit: visit) && NSApp?.isActive == true
                        }, openPrompt: {
                            review.openPrompt(from: route, visit: visit, task: task, store: store, model: model)
                        })
                        .id(visit)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(MainWindowMetrics.detailPadding)
                    }
                    // spec[impl ui.focus.navigation]
                    // Return targets the open panel. A request left here
                    // would take focus when a summary restores the chat.
                    .focusable()
                    .focusEffectDisabled()
                    .focused($reviewFocused)
                    .onChange(of: model.panelFocusRequest, initial: true) { _, request in
                        guard request == .session(task.hostIdentity),
                              SessionSummaryReview.current(store, model) == review else { return }
                        reviewFocused = true
                        model.panelFocusRequest = nil
                    }
                } else {
                    SessionDetailView(task: task, store: store, model: model, showDetails: route == .history)
                }
            }
            .onChange(of: route.review.map { $0 == SessionSummaryReview.current(store, model) } ?? true,
                      initial: true) { _, valid in
                if !valid { route = .conversation }
            }
        }
    }
}

@MainActor
final class SessionReaderDriver: SessionSurfaceDriver {
    private var session: String?
    private var copyVisit: UInt64?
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
        view.permitsCopy = { [weak self] node, target in
            guard let self, copyVisit == model.forumImageVisit else { return false }
            return bindings.permitsCopy(node, in: target)
        }
        view.cancelReview = { [weak self] in self?.dismissReview() }
        // spec[impl ui.focus.navigation]
        // Text and buttons share one responder. Retire the button's focus
        // before Return or Space can act on the previous frame.
        view.onTextFocus = { [weak self] in
            guard let self, let surface = self.view else { return }
            engine.releaseFocus()
            if engine.needsFrame {
                surface.requestFrame()
                surface.flushFrame()
            }
        }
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
        view?.onTextFocus = nil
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
            var installed = false
            await bindings.refresh { [weak self] in
                // The read runs in its own main-actor task, outside SwiftUI's
                // update. Attach the first editor here, before another grid
                // layout can get ahead of it. Let unsettled bounds catch up.
                guard let self, !Task.isCancelled, self.offer == key,
                      let session = self.session, self.model.panelSelection == session,
                      let view = self.view, view.editor == nil,
                      view.window != nil, !view.bounds.isEmpty else { return }
                self.dirty = true
                guard view.scene?.size == view.bounds.size,
                      let target = view.slots["reader"]?.node.target,
                      target.session == session, target.epoch == key.epoch else {
                    view.requestFrame(entering: true)
                    return
                }
                view.requestFrameNow()
                installed = view.editor != nil
            }
            // The installed frame observes any later change from Queue to
            // Reply. Failed reads and unmounted editors still need a tick.
            guard !installed, !Task.isCancelled, offer == key else { return }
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
        if copyVisit != model.forumImageVisit {
            view?.selection.clear()
            copyVisit = model.forumImageVisit
        }
        engine.show(reader)
        updateOffer(key)
    }

    override func tick() {
        guard let view, let session, let route else { return }
        if dirty { observe() }
        // Never keep a frame from a prior host on screen while the window
        // switches from a plain conversation to approval or recovery.
        guard let reader = engine.reader, reader.id == session, model.panelSelection == session,
              reader.composer?.steers != true || view.bounds.isEmpty ||
                  VaporScene.fitsEditor(view.bounds.size, reader: reader, mounted: view.editor?.target) else {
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
        case .submit(let reader), .steer(let reader):
            let steering: Bool
            if case .steer = command { steering = true } else { steering = false }
            if let editor = view.editor, let composer = reader.composer,
               editor.target.epoch == composer.epoch, editor.target.session == reader.id,
               editor.containsCommittedText(composer.draft) {
                if !bindings.submit(reader, steering: steering) { engine.refused(reader) }
            } else {
                engine.refused(reader)
            }
            dirty = true
        case .earlier(let reader, let control):
            bindings.earlier(reader, control)
            dirty = true
        case .original(let reader, let control):
            bindings.original(reader, control)
            dirty = true
        case .summaries(let reader):
            guard view.editor?.textView.hasMarkedText() != true,
                  let current = project(), reader.id == current.id, reader.epoch == current.epoch,
                  current.canCheckSummaries, let visit = SessionSummaryReview.current(store, model) else {
                dirty = true
                view.requestFrame()
                return
            }
            route?(.summaries(visit))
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
