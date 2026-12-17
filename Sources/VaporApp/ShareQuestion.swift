// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CoreImage.CIFilterBuiltins
import SwiftUI
import VaporMacCore
import VaporUI

/// Reads and writes always pass through the local person's installed CLI.
/// The iPhone receives only the coordinates of the reviewed form.
@MainActor
struct QuestionSharing {
    let item: NotificationFormList.Item
    let access: NotificationFormAccess
    let phones: (_ decision: Bool, _ selected: String?) async throws -> [QuestionPhone]
    let run: (String, Data) async throws -> Data

    struct Review {
        let phone: QuestionPhone
        let locator: PairedQuestionLocator
        let form: NotificationFormRecord
    }

    struct Grant: Decodable, Identifiable {
        let grant_id: String
        let device_id: String
        let notification_id: String
        let state: String
        var id: String { grant_id }
    }

    private struct Applied: Decodable { let applied: Bool }
    enum Problem: Error { case stale, unknown }

    static func local(_ store: PoolStore, item: NotificationFormList.Item, access: NotificationFormAccess,
                      live: @escaping @MainActor @Sendable () -> Bool) -> Self? {
        guard store.usesManagedHostEndpoint, !store.hasDaemonURLEnvOverride, store.notificationForms != nil else { return nil }
        let generation = store.connectionGeneration
        let current = { [weak store] in
            guard let store, !Task.isCancelled, generation == store.connectionGeneration,
                  SessionIdentity.same(store.notificationForms?.host, access.host) else { return false }
            return true
        }
        return Self(item: item, access: access, phones: { [weak store] decision, selected in
            guard current(), live(), let store, let token = store.cloudToken, !token.isEmpty else { return [] }
            if decision, store.daemonFeatures?.features.contains("paired-session-decisions-v1") != true { return [] }
            try CloudHostLinker.requirePerson()
            let phones = try await store.client.questionPhones(token: token, host: access.host, decision: decision, selected: selected)
            guard current() else { throw Problem.stale }
            return phones
        }, run: { op, body in
            let localOnly = op == "grants" || op == "revoke"
            guard current(), localOnly || live() else { throw Problem.stale }
            try CloudHostLinker.requirePerson()
            let raw = try await CloudHostLinker.runInstalledCLI(
                arguments: ["notification", "paired", op, "--stdin"], input: body, endpoint: .defaultLocal)
            guard current(), localOnly || live(), raw.count <= 128 * 1024 else { throw Problem.stale }
            return raw
        })
    }

    private func actions(_ form: NotificationFormRecord) throws -> [String] {
        guard let answer = form.request?.answer else { throw Problem.stale }
        let options = answer.options ?? []
        let allowed: [String]
        switch answer.kind {
        case "approval" where form.isPairedDecision:
            allowed = ["allow_once", "reject_once"]
        case "text" where options.isEmpty:
            allowed = ["reply"]
        case "choice", "multi":
            guard (2...8).contains(options.count), !options.contains(""),
                  Set(options.map { Data($0.utf8) }).count == options.count else { throw Problem.stale }
            allowed = [answer.kind == "choice" ? "choose" : "choose_many", "reply"]
        default:
            throw Problem.stale
        }
        let ids = form.actions(for: "ios").map(\.id).filter { allowed.contains($0) }
        guard access.surface == "mac", NotificationFormRecord.validID(item.id), form.id == item.id,
              item.session_id?.isEmpty == false, SessionIdentity.same(item.session_id, form.session_id),
              form.updated == item.updated, !ids.isEmpty, Set(ids).count == ids.count else { throw Problem.stale }
        return ids
    }

    func candidates() async throws -> [QuestionPhone] {
        let local = try await access.show(item.id)
        _ = try actions(local)
        return try await phones(local.isPairedDecision, nil)
    }

    func discover() async throws -> (grants: [Grant], phones: [QuestionPhone]) {
        let grants = try await openGrants()
        // A local withdrawal must remain available even if the relay cannot
        // list the destination anymore or the phone has been unpaired.
        guard grants.isEmpty else { return (grants, []) }
        return ([], try await candidates())
    }

    func prepare(_ phone: QuestionPhone) async throws -> Review {
        struct Prepare: Encodable {
            let host_id, device_id, notification_id, seen_updated: String
            let actions: [String]
        }
        let local = try await access.show(item.id)
        let ids = try actions(local)
        if local.isPairedDecision, try await !phones(true, phone.id).contains(phone) { throw Problem.stale }
        let body = Prepare(host_id: access.host, device_id: phone.id, notification_id: item.id,
                           seen_updated: item.updated, actions: ids)
        let bytes = try await run("prepare", JSONEncoder().encode(body))
        guard let response = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let rawLocator = response["locator"], let rawForm = response["form"] else { throw Problem.stale }
        let locator = try PairedQuestionLocator(JSONSerialization.data(withJSONObject: rawLocator))
        let form = try JSONDecoder().decode(NotificationFormRecord.self, from: JSONSerialization.data(withJSONObject: rawForm))
        guard SessionIdentity.same(locator.host_id, access.host), locator.device_id == phone.id,
              locator.notification_id == item.id, locator.seen_updated == item.updated,
              sameDecision(form, local), try actions(form) == ids, form.request?.actions.map(\.id) == ids,
              form.request?.actions.allSatisfy({ $0.surfaces == ["ios"] && !$0.label.isEmpty }) == true
        else { throw Problem.stale }
        return Review(phone: phone, locator: locator, form: form)
    }

    // Compare the original bytes even when the host reuses the same timestamp.
    private func sameDecision(_ form: NotificationFormRecord, _ local: NotificationFormRecord) -> Bool {
        guard form.request?.answer?.kind == "approval" || local.request?.answer?.kind == "approval" else { return true }
        func fields(_ row: NotificationFormRecord) -> [Data?] {
            [row.session_id, row.title, row.body, row.detail, row.request?.expires].map { $0.map { Data($0.utf8) } }
        }
        return form.isPairedDecision && local.isPairedDecision && fields(form) == fields(local)
    }

    func approve(_ review: Review) async throws -> String {
        let locator = review.locator
        guard SessionIdentity.same(locator.host_id, access.host), locator.notification_id == item.id,
              locator.device_id == review.phone.id, locator.seen_updated == item.updated,
              try await phones(review.form.isPairedDecision, review.phone.id).contains(review.phone) else { throw Problem.stale }
        let local = try await access.show(item.id)
        guard sameDecision(review.form, local), try actions(review.form) == actions(local),
              !Task.isCancelled else { throw Problem.stale }
        let data = try JSONEncoder().encode(locator)
        let code = try PairedQuestionLocator.code(for: data)
        let raw = try await run("approve", data)
        guard try JSONDecoder().decode(Applied.self, from: raw).applied else { throw Problem.unknown }
        let latest = try await access.show(item.id)
        guard sameDecision(review.form, latest), try actions(review.form) == actions(latest),
              !Task.isCancelled else { throw Problem.stale }
        return code
    }

    /// An interrupted approval can already be active. Show its revocation
    /// control on return instead of repeating approve or minting a new code.
    func openGrants() async throws -> [Grant] {
        struct Page: Decodable { let host_id: String; let grants: [Grant]; let next: String? }
        var body = ["host_id": access.host]
        var matches: [Grant] = []
        for _ in 0..<16 {
            let raw = try await run("grants", JSONEncoder().encode(body))
            let page = try JSONDecoder().decode(Page.self, from: raw)
            guard SessionIdentity.same(page.host_id, access.host), page.grants.count <= 64 else { throw Problem.stale }
            matches += page.grants.filter { $0.notification_id == item.id && ["active", "pending"].contains($0.state) }
            guard let next = page.next else { return matches }
            guard next > (body["after"] ?? "") else { throw Problem.stale }
            body["after"] = next
        }
        throw Problem.stale
    }

    func revoke(_ id: String) async throws {
        guard id.hasPrefix("n-"), id.utf8.count == 34 else { throw Problem.stale }
        let body = try JSONEncoder().encode(["host_id": access.host, "grant_id": id])
        let raw = try await run("revoke", body)
        guard try JSONDecoder().decode(Applied.self, from: raw).applied else { throw Problem.unknown }
    }
}

@MainActor
struct ShareQuestion: View {
    let sharing: QuestionSharing
    private enum Screen {
        case local, choose, working, review(QuestionSharing.Review)
        case code(QuestionSharing.Review, CGImage)
        case failed
    }

    @State private var screen: Screen = .local
    @State private var phones: [QuestionPhone] = []
    @State private var active: [QuestionSharing.Grant] = []
    @State private var operation: Task<Void, Never>?
    @State private var scroll = VaporScrollController()
    @Environment(\.scenePhase) private var scene

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if case .local = screen {
                if !active.isEmpty {
                    Button("Manage sharing") { load() }
                        .accessibilityIdentifier("vapor.question.manage")
                } else if !phones.isEmpty {
                    Button("Answer on iPhone") { load() }
                        .accessibilityIdentifier("vapor.question.share")
                }
                NotificationFormView(access: sharing.access, notificationID: sharing.item.id)
            } else {
                VaporSmoothScrollView(controller: scroll) {
                    VStack(alignment: .leading, spacing: 10) {
                        content
                        Button("Back to request") { reset() }
                            .accessibilityIdentifier("vapor.question.back")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .vaporPageMargin(.compact)
                }
            }
        }
        .buttonStyle(VaporActionButtonStyle(compact: true))
        .font(VaporFont.reading(13))
        .privacySensitive()
        .task { await discover() }
        .onChange(of: scene) { _, value in if value != .active { reset() } }
        .onDisappear { reset() }
    }

    @ViewBuilder private var content: some View {
        switch screen {
        case .local: EmptyView()
        case .working: Text("Checking this request…")
        case .choose:
            if active.isEmpty {
                Text("Choose an iPhone").font(VaporFont.bold(15))
                Text("You’ll review the request before sharing it.")
                ForEach(phones) { phone in
                    Button { perform { .review(try await sharing.prepare(phone)) } } label: {
                        Text(verbatim: phone.name + " · " + phone.id.suffix(6))
                    }
                    .accessibilityIdentifier("vapor.question.phone." + phone.id)
                }
            } else {
                let shared = active.contains { $0.state == "active" }
                Text(shared ? "Shared with iPhone" : "Unfinished review").font(VaporFont.bold(15))
                if shared {
                    Text("Stop sharing before creating another code. An answer already sent will be kept.")
                } else {
                    Text("Nothing has been shared. Discard this review to choose a phone again.")
                }
                ForEach(active) { grant in
                    let label = grant.state == "active" ? "Stop sharing" : "Discard review"
                    Button(label + " · " + grant.device_id.suffix(6)) { revoke(grant.id) }
                }
            }
        case .review(let review):
            let decision = review.form.request?.answer?.kind == "approval"
            Text(decision ? "Share one permission request" : "Share one question").font(VaporFont.bold(15))
            Text(verbatim: review.phone.name + " · " + review.phone.id)
                .foregroundStyle(VaporTheme.inkMuted)
            Text(verbatim: review.form.title).font(VaporFont.bold(14))
            if let body = review.form.body { Text(verbatim: body) }
            if let detail = review.form.detail { Text(verbatim: detail) }
            if let options = review.form.request?.answer?.options {
                ForEach(options, id: \.self) { Text(verbatim: "• " + $0) }
            }
            if let request = review.form.request {
                Text(verbatim: "Allowed on iPhone · " + request.actions.map(\.label).joined(separator: " · "))
                if let expires = request.expires { Text("Expires \(expires)") }
            }
            Text(decision
                 ? "This iPhone can allow or reject this request once. Sharing stays on until the request changes or you stop sharing."
                 : "This iPhone can answer once. Closing this view keeps access until the question changes or you stop sharing.")
            Button(decision ? "Share this request" : "Allow this iPhone") {
                perform {
                    let code = try await sharing.approve(review)
                    guard let image = questionCodeImage(code) else { throw QuestionSharing.Problem.unknown }
                    return .code(review, image)
                }
            }
            .accessibilityIdentifier("vapor.question.allow")
        case .code(let review, let image):
            Text("Open this session on \(review.phone.name), choose Scan request and tap the code in the viewfinder.")
            Image(decorative: image, scale: 1).interpolation(.none).resizable().scaledToFit()
                .frame(maxWidth: 208).padding(16).background(.white)
                .accessibilityLabel("Code for one reviewed request")
            Button("Stop sharing") { revoke(review.locator.grant_id) }
                .accessibilityIdentifier("vapor.question.revoke")
        case .failed:
            Text("Couldn’t confirm access. Check sharing before trying again.")
            Button("Check sharing") { load() }
                .accessibilityIdentifier("vapor.question.check")
        }
    }

    private func discover() async {
        guard let options = try? await sharing.discover(), !Task.isCancelled else { return }
        active = options.grants
        phones = options.phones
    }

    private func load() {
        perform {
            active = try await sharing.openGrants()
            return .choose
        }
    }

    private func revoke(_ id: String) {
        perform {
            try await sharing.revoke(id)
            await discover()
            return .local
        }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Screen) {
        guard operation == nil else { return }
        screen = .working
        operation = Task { @MainActor in
            let next = (try? await action()) ?? .failed
            guard !Task.isCancelled else { return }
            operation = nil
            screen = next
        }
    }

    private func reset() {
        operation?.cancel()
        operation = nil
        screen = .local
    }
}

func questionCodeImage(_ code: String) -> CGImage? {
    let filter = CIFilter.qrCodeGenerator()
    filter.message = Data(code.utf8)
    guard let image = filter.outputImage else { return nil }
    return CIContext().createCGImage(image, from: image.extent)
}
