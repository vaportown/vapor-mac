// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import AppKit
import VaporMacCore
import VaporUI

extension MainWindowModel {
    func showsForumImage(_ identity: String, visit: UInt64) -> Bool {
        visit == forumImageVisit && pane == .sessions && !sessionsCovered
            && (!compactLayout || compactShowsDetail) && pendingSelection == nil
            && SessionIdentity.same(selection, identity) && SessionIdentity.same(panelSelection, identity)
    }
}

extension MainWindowView {
    // spec[impl forum.page.rich]
    func forumImages(for task: TaskRecord) -> MacForumImageAccess? {
        let store = store
        let model = model
        guard let scope = SharedChapterScope(task), let host = task.hostId,
              store.daemonFeatures?.features.contains("files-preview-person-v1") == true,
              SessionIdentity.same(host, store.confirmedApprovalHost) else { return nil }
        let generation = store.connectionGeneration
        let visit = model.forumImageVisit
        let record = FieldQuoteRecord.session(task)
        let subject = FieldSubject(task, mode: .local(.defaultLocal), hosts: store.state.hosts)
        let identity = task.hostIdentity
        let directory = task.cwd
        let current: @MainActor @Sendable () -> Bool = {
            store.isMainWindowOpen && NSApp.isActive && !store.accountPresentation.subscriptionRequired
                && generation == store.connectionGeneration && SessionIdentity.same(host, store.confirmedApprovalHost)
                && store.daemonFeatures?.features.contains("files-preview-person-v1") == true
                && model.showsForumImage(identity, visit: visit)
        }
        let selected: @MainActor @Sendable () throws -> TaskRecord = {
            guard !Task.isCancelled, current(), let row = scope.resolve(in: store.state),
                  FieldQuoteRecord.session(row) == record, SessionIdentity.same(row.cwd, directory),
                  subject == FieldSubject(row, mode: .local(.defaultLocal), hosts: store.state.hosts),
                  subject.permits(.local(.defaultLocal), projects: store.workspaceProjects)
            else { throw CancellationError() }
            try CloudHostLinker.requirePerson()
            return row
        }
        return MacForumImageAccess(subject: subject, record: record, generation: generation, visit: visit,
                                   current: current) { file, index in
            let query = try file.command(for: selected(), index: index)
            let data = try await CloudHostLinker.runInstalledCLI(arguments: ["files", "preview", "--stdin"],
                input: query, endpoint: .defaultLocal, timeout: .seconds(6))
            _ = try selected()
            return data
        }
    }
}
#endif
