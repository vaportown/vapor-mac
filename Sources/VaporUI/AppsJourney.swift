// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import Foundation
import VaporMacCore

/// An in-memory shelf for the offscreen Mac and iPhone Back journeys.
/// Only list reads are accepted. Changing the input simulates another window.
public actor AppsShelfJourney: NativeAppsServing {
    private var newer = 0
    public init() {}

    func prepend(_ count: Int) { newer += count }

    public func perform(_ command: NativeAppsCommand, revision: UInt64?) async throws -> NativeAppsSnapshot {
        guard command == .list else { throw NativeAppsError("This shelf is read-only.") }
        let items: [[String: Any]] = ((1 - newer)...68).map { number in
            let title = switch number {
            case 1: "Night trains"
            case 68: "Inside a tide pool"
            default: "Field guide \(number)"
            }
            let values = ["title": title, "note": number == 68 ? "Bring this on the coast walk." : "",
                          "url": "", "date": "", "tag": ""]
            return ["id": "book-\(number)", "values": values, "favorite": false]
        }
        let design: [String: Any] = [
            "id": "books", "format": "v1", "version": 1, "name": "Reading list", "itemLabel": "Book",
            "query": "items", "layout": "list", "fields": ["note", "url", "date", "tag"]
        ]
        let app: [String: Any] = ["id": "reading", "view": design, "mine": true, "items": items, "history": []]
        let data = try JSONSerialization.data(withJSONObject: ["revision": newer + 1, "apps": [app]])
        return try JSONDecoder().decode(NativeAppsSnapshot.self, from: data)
    }

    public func preview(_ url: URL, revision: UInt64) async throws -> (NativeAppsSnapshot, String) {
        throw NativeAppsError("This shelf is read-only.")
    }
}

/// Run the shipping editor against a new library, including its own signing key.
@MainActor
public final class AppsJourney {
    public enum Scene: String {
        case empty = "apps-empty"
        case items = "apps-items"
        case design = "apps-design"
        case share = "apps-share"
    }

    public let model: NativeAppsModel
    private let folder: URL
    private static let books: [NativeAppValues] = [
        ("Night trains", "Compare the maps in chapter three.", "Next"),
        ("Inside a tide pool", "Bring this on the coast walk.", "Read"),
    ].map { title, note, tag in
        var values = NativeAppValues()
        values.title = title
        values.note = note
        values.tag = tag
        return values
    }

    public init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        model = NativeAppsModel(client: NativeAppsClient(directory: folder.appendingPathComponent("apps")))
    }

    public func close() throws {
        try FileManager.default.removeItem(at: folder)
    }

    // spec[verify app.native.local+3]
    public func populate() async {
        guard matches(.empty) else { return }
        await model.apply(.create(name: "Reading list"))
        guard let app = model.app, app.items.isEmpty else { return }
        model.editDesign()
        model.draft?.itemLabel = "Book"
        model.draft?.layout = .tag
        model.draft?.fields = [.note, .tag]
        await model.saveDesign()
        guard model.error == nil else { return }
        for values in Self.books {
            await model.apply(.save(app: app.id, id: nil, values: values))
            guard model.error == nil else { return }
        }
        // Reopen from disk before selecting the app on either platform.
        await model.reload()
    }

    #if os(iOS)
    public func prepare(_ scene: Scene) async {
        await model.load()
        guard scene != .empty else { return }
        await populate()
        guard model.error == nil, model.page == .library, let id = model.snapshot?.apps.first?.id else { return }
        model.show(id)
        if scene == .design { model.editDesign() }
        if scene == .share { await model.previewShare() }
    }
    #endif

    // spec[verify app.share.definition]
    public func matches(_ scene: Scene) -> Bool {
        guard let snapshot = model.snapshot, !model.busy, model.error == nil,
              snapshot.file == nil, model.export == nil else { return false }
        if scene == .empty { return model.page == .library && snapshot.apps.isEmpty }
        guard snapshot.apps.count == 1, let app = model.app, app.mine,
              app.view.name == "Reading list", app.view.itemLabel == "Book",
              app.view.layout == .tag, app.view.fields == [.note, .tag] else { return false }
        let groups = app.groups(matching: model.search)
        guard groups.map(\.title) == Self.books.map(\.tag),
              groups.flatMap(\.items).map(\.values) == Self.books else { return false }
        switch scene {
        case .empty: return false
        case .items: return model.page == .app
        case .design: return model.page == .design && model.draft == app.view
        case .share:
            return model.page == .review && model.review?.kind == .share
                && model.review?.definition == app.view && model.review?.app == app.id
        }
    }
}
#endif
