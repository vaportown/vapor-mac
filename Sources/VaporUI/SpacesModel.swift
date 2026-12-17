// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation
import VaporMacCore

/// The account store invalidates this visit on every credential change. Views keep
/// the visit, never a copy of a keychain token.
@MainActor
public struct SpacesAccount {
    let visit: UUID
    let credential: () -> String?

    public init(visit: UUID, credential: @escaping () -> String?) {
        self.visit = visit
        self.credential = credential
    }
}

// spec[impl shared-space.private.choices]
struct SpacePreferences: Codable {
    var designID: String?
    var favorites: Set<String> = []
}

// spec[impl shared-space.separate+2]
@MainActor @Observable
final class SpacesModel {
    enum Page: Equatable {
        case home, create, join(String), address
        case list, people, design, item(String), compose, edit(String), copy(String?)
    }

    private let account: SpacesAccount?
    private let service: any SpaceServing
    private let preferences: UserDefaults
    private var visit = UUID()
    private var background: UUID?
    private(set) var accessNotice: String?
    var suspended: Bool { background != nil }
    var shouldCheckAccess: Bool { suspended && !busy && accessNotice == nil }
    private(set) var index: SpacesIndex?
    private(set) var detail: SpaceDetail?
    private(set) var page = Page.home
    private(set) var busy = false
    private(set) var review: SpaceCommand?
    private(set) var installation: (file: String, review: NativeAppReview)?
    private(set) var uncertain: Data?
    private(set) var choices = SpacePreferences()
    private(set) var changedItem: SpaceItem?
    private(set) var message: String?
    private(set) var scroll = 0
    private(set) var setup: String?
    var name = ""
    var label = ""
    var recipient = ""
    var address = ""
    static let pageSize = 60
    private(set) var itemPosition = VaporListPosition()
    var visibleItems = pageSize
    var search = "" {
        didSet {
            guard !oldValue.utf8.elementsEqual(search.utf8) else { return }
            visibleItems = Self.pageSize
            itemPosition.resetSearch()
        }
    }
    var draft = NativeAppValues()

    init(account: SpacesAccount?, service: any SpaceServing = SpaceService(), preferences: UserDefaults = .standard) {
        self.account = account
        self.service = service
        self.preferences = preferences
    }

    var canRefresh: Bool {
        guard review == nil, installation == nil, !busy, !suspended else { return false }
        switch page {
        case .home, .list, .item: return true
        default: return false
        }
    }

    private func navigate(_ target: Page) {
        message = nil
        page = target
        scroll &+= 1
    }

    private func resetItems() {
        itemPosition = VaporListPosition()
        visibleItems = Self.pageSize
        search = ""
    }

    func show(_ target: Page) {
        guard !busy, review == nil, installation == nil else { return }
        setup = nil
        name = ""
        label = ""
        recipient = ""
        address = ""
        changedItem = nil
        draft = NativeAppValues()
        if case .edit(let id) = target, let item = detail?.items.first(where: { $0.id == id }) {
            draft = item.values
        }
        if case .list = target {
            switch page {
            case .item: break // Back to this membership's filtered results.
            default: resetItems()
            }
        }
        navigate(target)
    }

    // spec[impl shared-space.copy.empty]
    func copySetup() {
        guard let space = detail else { return }
        show(.create)
        setup = choices.designID
        name = space.name
        resetItems()
        detail = nil
        choices = SpacePreferences()
    }

    func copy(_ values: NativeAppValues) {
        show(.compose)
        draft = values
    }

    func dismissReview() {
        guard !busy, uncertain == nil else { return }
        review = nil
        installation = nil
        navigate(page)
    }

    func close() {
        visit = UUID()
        background = nil
        accessNotice = nil
        busy = false
        index = nil
        detail = nil
        review = nil
        installation = nil
        uncertain = nil
        choices = SpacePreferences()
        resetItems()
        show(.home)
    }

    private func current(_ id: UUID) -> Bool {
        guard visit == id else { return false }
        guard account?.credential() != nil else {
            close()
            message = "Sign in to Vapor to open Spaces. Personal apps work offline."
            return false
        }
        return true
    }

    private func request<T: Decodable>(_ id: UUID, _ operation: SpaceRequest) async throws -> T {
        guard visit == id, let token = account?.credential() else { throw SpaceFailure.signIn }
        let data = try await service.send(operation, token: token)
        guard current(id) else { throw SpaceFailure.signIn }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func load(_ id: UUID, space: String?, item: String? = nil, keepPage: Bool = false,
                      checking: UUID? = nil, recoveringEdit: Bool = false) async {
        do {
            if let space, let code = index?.code {
                let result: SpaceDetail = try await request(id, .detail(id: space, code: code))
                guard checking == nil || checking == background else { return }
                guard result.id == space, SpaceAddress.isID(result.generation),
                      result.members.contains(where: { $0.id == result.me }),
                      item == nil || result.items.contains(where: { $0.id == item }) else {
                    throw SpaceFailure.unavailable
                }
                let sameMembership = detail?.generation == result.generation
                if !keepPage || !sameMembership || detail?.id != result.id || detail?.me != result.me
                    || detail?.role != result.role || detail?.archived != result.archived {
                    resetItems()
                }
                detail = result
                choices = preferences.data(forKey: preferencesKey(result)).flatMap {
                    try? JSONDecoder().decode(SpacePreferences.self, from: $0)
                } ?? SpacePreferences()
                if !keepPage || !sameMembership {
                    address = ""
                    navigate(item.map { .item($0) } ?? .list)
                }
            } else {
                let result: SpacesIndex = try await request(id, .index)
                guard checking == nil || checking == background else { return }
                guard SpaceAddress.isCode(result.code) else { throw SpaceFailure.unavailable }
                index = result
                resetItems()
                detail = nil
                choices = SpacePreferences()
                if !keepPage { navigate(.home) }
            }
            message = nil
        } catch {
            guard current(id), checking == nil || checking == background else { return }
            let failure = error as? SpaceFailure
            if checking != nil || recoveringEdit {
                // Network errors and rate limits say nothing about membership or
                // an earlier write. Keep the review behind a manual access check.
                switch failure {
                case .retry, .limit, .stale, nil:
                    if !suspended { suspend() }
                    accessNotice = failure == .limit
                        ? "Wait a minute before checking your access again."
                        : "Could not check your access. Check your connection and try again."
                    return
                case .unavailable, .signIn, .invalid: break
                }
            }
            close()
            switch failure {
            case .signIn: message = "Sign in to Vapor to open Spaces."
            case .unavailable: message = "That space or item is unavailable."
            case .limit: message = "Wait a minute before trying again."
            default: message = "Could not load Spaces. Check your connection and choose Retry."
            }
        }
    }

    func open(space: String? = nil, item: String? = nil, keepPage: Bool = false) async {
        guard !busy, !suspended, review == nil, installation == nil, current(visit) else { return }
        busy = true
        let id = visit
        await load(id, space: space, item: item, keepPage: keepPage)
        if visit == id { busy = false }
    }

    func refresh() async {
        guard canRefresh else { return }
        let item: String? = if case .item(let id) = page { id } else { nil }
        await open(space: detail?.id, item: item, keepPage: true)
    }

    // Switching to another app to fetch an address or code must keep the draft.
    // Hide the old view until the same credential and membership check out again.
    func suspend() { background = UUID() }

    func resume() async {
        guard !busy, let background, current(visit) else { return }
        busy = true
        accessNotice = nil
        let id = visit
        defer {
            if visit == id {
                busy = false
                if self.background == background, accessNotice == nil { self.background = nil }
            }
        }
        let previous = detail
        let reader = index?.code
        await load(id, space: previous?.id, keepPage: true, checking: background)
        guard current(id), self.background == background, accessNotice == nil else { return }
        guard reader == index?.code, previous?.generation == detail?.generation, previous?.me == detail?.me else {
            close()
            message = "Your access changed. Reopen Spaces to continue."
            return
        }
        // Never turn an uncertain write into a new command, even after an
        // intervening edit. The service reconciles the exact prior request.
        guard uncertain == nil else {
            message = "Retry the previous request to check whether it went through."
            return
        }
        var invalid = previous?.audience != detail?.audience
        if case .join(let invite) = page, index?.invites.contains(where: { $0.id == invite }) != true {
            review = nil
            navigate(.home)
            message = "This invitation is unavailable."
            return
        }
        if let detail {
            switch page {
            case .item(let item), .edit(let item):
                guard let saved = detail.items.first(where: { $0.id == item }) else {
                    review = nil
                    draft = NativeAppValues()
                    navigate(.list)
                    message = "This item is unavailable."
                    return
                }
                if saved.revision != previous?.items.first(where: { $0.id == item })?.revision {
                    if case .edit = page { changedItem = saved }
                    invalid = true
                }
            default: break
            }
            if detail.archived && previous?.archived == false {
                review = nil
                installation = nil
                navigate(.list)
                draft = NativeAppValues()
                return
            }
        }
        if invalid {
            review = nil
            installation = nil
            message = "This space changed. Check the latest version before continuing."
            scroll &+= 1
        }
    }

    private func preferencesKey(_ space: SpaceDetail) -> String {
        "vapor.spaces.\(space.id).\(space.generation)"
    }

    func customize(design: String? = nil, favorite: String? = nil) {
        guard let detail else { return }
        if let favorite {
            guard detail.items.contains(where: { $0.id == favorite }) else { return }
            if !choices.favorites.insert(favorite).inserted { choices.favorites.remove(favorite) }
        } else {
            choices.designID = design
        }
        choices.favorites.formIntersection(detail.items.map(\.id))
        preferences.set(try? JSONEncoder().encode(choices), forKey: preferencesKey(detail))
    }

    func prepare(_ change: SpaceChange) {
        guard !busy, let code = index?.code, review == nil, installation == nil else { return }
        review = SpaceCommand(code: code, detail: detail, change: change)
        navigate(page)
    }

    // spec[impl shared-space.membership]
    func confirm(apps: NativeAppsModel) async {
        guard !busy, !suspended, var command = review, current(visit) else { return }
        let reconciling = uncertain != nil
        let id = visit
        busy = true
        defer { if visit == id { busy = false } }
        do {
            let bytes: Data
            if let uncertain {
                bytes = uncertain
            } else {
                if case .offer(let preview) = command.change {
                    command.package = try await apps.signDesign(preview)
                    guard current(id) else { return }
                }
                bytes = try command.bytes()
            }
            uncertain = bytes
            let result: SpaceReceipt = try await request(id, .submit(bytes))
            guard result.ok, SpaceAddress.isID(result.spaceId),
                  command.detail == nil || result.spaceId == command.detail?.id else { throw SpaceFailure.retry }
            uncertain = nil
            review = nil
            changedItem = nil
            draft = NativeAppValues()
            recipient = ""
            label = ""
            name = ""
            switch command.change {
            case .leave, .decline:
                if case .leave = command.change, let detail { preferences.removeObject(forKey: preferencesKey(detail)) }
                await load(id, space: nil)
            case .create:
                let design = setup
                setup = nil
                await load(id, space: result.spaceId)
                if current(id), let design { customize(design: design) }
            default: await load(id, space: result.spaceId)
            }
        } catch let error as NativeAppsError {
            guard current(id) else { return }
            review = nil
            message = error.message
        } catch {
            guard current(id) else { return }
            switch error as? SpaceFailure {
            case .unavailable, .signIn:
                close()
                message = "This action is unavailable. Reopen Spaces to check your access."
            case .stale:
                uncertain = nil
                review = nil
                let editing = switch command.change {
                case .add, .edit: true
                default: false
                }
                await load(id, space: detail?.id, recoveringEdit: editing)
                guard current(id), accessNotice == nil, let detail, !detail.archived,
                      detail.generation == command.detail?.generation else { return }
                switch command.change {
                case .add(let values): navigate(.compose); draft = values
                case .edit(let previous, let values):
                    if let saved = detail.items.first(where: { $0.id == previous.id && $0.author == detail.me }) {
                        navigate(.edit(saved.id))
                        changedItem = saved
                        draft = values
                    }
                default: break
                }
                message = "This review expired or the space changed. Check the latest version and review again."
            case .limit where reconciling:
                // A rate limit can precede receipt lookup. Keep the earlier request.
                message = "Wait a minute and retry this request to check whether it went through."
            case .invalid, .limit:
                uncertain = nil
                review = nil
                message = error as? SpaceFailure == .limit
                    ? "Space or request limit reached. Check capacity or try later."
                    : "Check the field lengths, date, and HTTPS link before reviewing again."
            default:
                message = "No confirmation yet. Retrying checks the same request."
            }
            scroll &+= 1
        }
    }

    func previewDesign(_ app: NativeApp, apps: NativeAppsModel) async {
        guard !busy, current(visit) else { return }
        let id = visit
        busy = true
        let preview = try? await apps.reviewDesign(.previewShare(app: app.id, selection: nil))
        guard current(id) else { return }
        busy = false
        guard let preview, preview.kind == .share else {
            message = "Could not prepare this design. Return to Apps and try again."
            return
        }
        prepare(.offer(preview))
    }

    func previewOffer(_ offer: SpaceOffer, apps: NativeAppsModel) async {
        guard !busy, current(visit) else { return }
        let id = visit
        busy = true
        let result = try? await apps.reviewDesign(.previewOpen(file: offer.package))
        guard current(id) else { return }
        busy = false
        guard let result, result.kind == .add || result.kind == .update else {
            message = "Vapor could not verify a new design or update in this offer."
            return
        }
        installation = (offer.package, result)
        navigate(page)
    }

    func install(apps: NativeAppsModel) async {
        guard !busy, !suspended, let installation, current(visit) else { return }
        let id = visit
        busy = true
        defer { if visit == id { busy = false } }
        do {
            let installed = try await apps.installDesign(installation.file, preview: installation.review)
            guard current(id) else { return }
            self.installation = nil
            customize(design: installed)
            navigate(.list)
        } catch {
            guard current(id) else { return }
            self.installation = nil
            message = "Could not install this design. Return to Apps and review the offer again."
        }
    }
}

extension SpacesModel {
    func groups(_ space: SpaceDetail, design: NativeAppDesign?) -> [(key: String, value: [SpaceItem])] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let shown = space.items.reversed().filter { item in
            query.isEmpty || item.values.title.localizedCaseInsensitiveContains(query)
                || NativeAppDesign.Field.allCases.contains { item.value($0).localizedCaseInsensitiveContains(query) }
        }
        let sorted = shown.filter { choices.favorites.contains($0.id) } + shown.filter { !choices.favorites.contains($0.id) }
        guard !sorted.isEmpty else { return [] }
        guard let field = design?.layout.group else { return [("", sorted)] }
        let byField = Dictionary(grouping: sorted) { $0.value(field) }
        return byField.keys.sorted().map { ($0, byField[$0] ?? []) }
    }
}
