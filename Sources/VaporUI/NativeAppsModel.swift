// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation
import VaporMacCore

/// One library per window, kept apart from the selected session or host.
@MainActor
@Observable
public final class NativeAppsModel {
    enum Page { case library, create, app, item, design, source, history, choices, review, deleteApp, deleteItem }
    typealias Change = NativeAppDesign.Change
    private let client: any NativeAppsServing
    private var pinnedID: String?
    private(set) var page: Page = .library
    private(set) var busy = false
    private(set) var snapshot: NativeAppsSnapshot?
    private(set) var activeID: String?
    private var inputFile: String?
    private var outgoingSelection: [Change]?
    struct Conflict: Equatable {
        let draft: String
        let saved: String?
        let canKeep: Bool
    }
    private(set) var conflict: Conflict?
    var search = ""
    var name = ""
    var draft: NativeAppDesign?
    var source = ""
    var editingID: String?
    var values = NativeAppValues()
    var selected = Set<Change>()
    var details = false
    var error: String?
    var choosingFile = false
    var export: NativeAppDocument?

    var app: NativeApp? { snapshot?.app(activeID) }
    var item: NativeAppItem? { app?.items.first { $0.id == editingID } }
    var review: NativeAppReview? { snapshot?.review }
    var selection: [Change] { Change.allCases.filter(selected.contains) }

    public init(client: any NativeAppsServing = NativeAppsClient()) {
        self.client = client
    }

    init?(pin id: String, snapshot: NativeAppsSnapshot, client: any NativeAppsServing) {
        guard let pinned = snapshot.pinned(id) else { return nil }
        self.client = client
        pinnedID = id
        self.snapshot = pinned
        show(id)
    }

    public func load() async {
        if page == .library, !choosingFile, export == nil, error == nil { await reload() }
    }

    func reload() async {
        let original = app
        let edited = item?.values
        await send(.list) { _ in
            // A different window may have changed an unrelated book. Refresh the
            // revision without leaving the editor or submitting another write.
            switch page {
            case .create: break
            case .item, .deleteItem:
                go(.item)
                if original?.view != app?.view || edited != item?.values {
                    let sameFields = original?.view.inputs == app?.view.inputs
                    conflict = Conflict(draft: text(values), saved: item.map { text($0.values) },
                                        canKeep: sameFields && (editingID == nil || item != nil))
                }
            case .design, .source, .history, .deleteApp:
                if page != .source { go(.design) }
                if original?.view != app?.view {
                    conflict = Conflict(draft: page == .source ? source : (try? draft?.source) ?? "",
                                        saved: try? app?.view.source,
                                        canKeep: draft?.id == app?.view.id && draft?.version == app?.view.version)
                }
            default: library()
            }
        }
    }

    private func text(_ item: NativeAppValues) -> String {
        [item.title, item.note, item.url, item.date, item.tag].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    func finishComparison(keepDraft: Bool) {
        guard let conflict, !keepDraft || conflict.canKeep else { return }
        self.conflict = nil
        if !keepDraft {
            if let app { show(app.id) } else { library() }
        }
    }

    private func go(_ next: Page) {
        error = nil
        details = false
        page = next
        if next != .review {
            inputFile = nil
            outgoingSelection = nil
        }
    }

    func library() {
        activeID = nil
        search = ""
        go(.library)
    }

    func newApp() {
        name = ""
        go(.create)
    }

    func show(_ id: String) {
        if activeID != id { search = "" }
        activeID = id
        go(.app)
    }

    func back() {
        guard conflict == nil else { return }
        switch page {
        case .create, .app, .library: library()
        case .review where inputFile != nil: library()
        case .review where outgoingSelection != nil: go(.choices)
        case .source, .deleteApp, .history: go(.design)
        case .deleteItem: go(.item)
        case .item, .design, .choices, .review: go(.app)
        }
    }

    func editItem(_ item: NativeAppItem? = nil) {
        editingID = item?.id
        values = item?.values ?? NativeAppValues()
        go(.item)
    }

    func editDesign() {
        draft = app?.view
        go(.design)
    }

    func editSource() {
        do {
            source = try draft?.source ?? ""
            go(.source)
        } catch { self.error = "Could not display this design." }
    }

    func history() { go(.history) }
    func confirmDeletion() { go(page == .item ? .deleteItem : .deleteApp) }

    func chooseChanges() {
        selected = Set(app?.edits ?? [])
        go(.choices)
    }

    private func call(_ action: @MainActor () async throws -> Void) async {
        guard !busy, conflict == nil else { return }
        busy = true
        error = nil
        defer { busy = false }
        do { try await action() }
        catch let problem as NativeAppsError { error = problem.message }
        catch { self.error = "Could not open or save the app. Try again." }
    }

    private func send(_ command: NativeAppsCommand, next: (NativeAppsSnapshot) -> Void) async {
        await call {
            if let pinnedID {
                switch command {
                case .list: break
                case .save(let app, nil, _) where SessionIdentity.same(app, pinnedID): break
                default: throw NativeAppsError("Open Apps to edit the library.")
                }
            }
            let result = try await client.perform(command, revision: snapshot?.revision)
            if let pinnedID {
                guard let selection = result.pinned(pinnedID) else {
                    throw NativeAppsError("This app isn’t available on this device.")
                }
                snapshot = selection
                next(selection)
            } else {
                snapshot = result
                next(result)
            }
        }
    }

    func apply(_ command: NativeAppsCommand) async {
        await send(command) { result in
            if case .save = command { self.search = "" }
            if let id = result.focus { self.show(id) } else { self.library() }
        }
    }

    func saveDesign() async {
        guard var draft, let id = activeID else { return }
        draft.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.itemLabel = draft.itemLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let json = page == .source ? source : try draft.source
            await apply(.edit(app: id, source: json))
        } catch { self.error = "Could not save this design." }
    }

    // spec[impl app.share.definition]
    func previewShare(suggest: Bool = false) async {
        guard let id = activeID else { return }
        let keys = suggest ? selection : nil
        await send(.previewShare(app: id, selection: keys)) { _ in
            self.outgoingSelection = keys
            self.go(.review)
        }
    }

    func previewFile(_ url: URL) async {
        guard let revision = snapshot?.revision else { return }
        await call {
            let (result, file) = try await client.preview(url, revision: revision)
            guard let info = result.review else { throw NativeAppsError("Could not preview this app.") }
            snapshot = result
            inputFile = file
            selected = Set(info.suggested)
            go(.review)
        }
    }

    // spec[impl app.revision.proposal]
    func accept() async {
        guard let info = review, page == .review else { return }
        if let inputFile {
            let keys = info.kind == .proposal ? selection : nil
            await apply(.open(file: inputFile, selection: keys))
        } else if let id = info.app {
            await send(.share(app: id, selection: outgoingSelection)) { result in
                guard let file = result.file else { self.error = "Preview this app again."; return }
                self.show(id)
                self.export = NativeAppDocument(file: file, review: info)
            }
        }
    }
}

extension NativeAppsModel {
    // spec[impl app.share.definition]
    // Space packages go through the same Rust verifier and revision checks as files.
    func reviewDesign(_ command: NativeAppsCommand) async throws -> NativeAppReview {
        guard case .library = page, !busy, let revision = snapshot?.revision else {
            throw NativeAppsError("Reload Apps before reviewing a design.")
        }
        switch command {
        case .previewOpen, .previewShare(_, nil): break
        default: throw NativeAppsError("Choose an app design.")
        }
        let result = try await client.perform(command, revision: revision)
        guard snapshot?.revision == revision, let review = result.review else {
            throw NativeAppsError("Reload Apps and review the design again.")
        }
        snapshot = result
        return review
    }

    func signDesign(_ preview: NativeAppReview) async throws -> String {
        guard !busy, preview.kind == .share, preview == review,
              let id = preview.app, let revision = snapshot?.revision else {
            throw NativeAppsError("Review this design again before sharing.")
        }
        let result = try await client.perform(.share(app: id, selection: nil), revision: revision)
        guard let file = result.file else { throw NativeAppsError("Could not prepare this design.") }
        snapshot = result
        return file
    }

    func installDesign(_ file: String, preview: NativeAppReview) async throws -> String {
        guard !busy, preview.kind == .add || preview.kind == .update, preview == review,
              let revision = snapshot?.revision else { throw NativeAppsError("Review this design again.") }
        let result = try await client.perform(.open(file: file, selection: nil), revision: revision)
        snapshot = result
        guard let installed = result.app(result.focus) else { throw NativeAppsError("Reload Apps to find this design.") }
        return installed.id
    }
}
