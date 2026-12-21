// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import SwiftUI
import VaporMacCore

/// A persistent pin only names a tab number. A new Browser process can
/// reuse it. The only action here is to review the current session in Vapor.
@MainActor
package struct MissionBrowserSource {
    package typealias Review = @MainActor () -> Bool
    let review: (VaporMission, String) -> Review?
    let refresh: (VaporMission) async -> Bool

    package init(review: @escaping (VaporMission, String) -> Review?,
                 refresh: @escaping (VaporMission) async -> Bool) {
        self.review = review
        self.refresh = refresh
    }
}

package extension EnvironmentValues {
    @Entry var missionBrowserSource: MissionBrowserSource?
}

struct MissionBrowserReview: View {
    let model: MissionWorkspaceModel
    let page: FieldForumReading
    let tab: ConversationPanel.Tab
    let current: () -> Bool

    @Environment(\.missionBrowserSource) private var source
    @Environment(\.conversationPanelSource) private var panel
    @State private var pending: Task<Void, Never>?
    @State private var changed = false

    var body: some View {
        VaporSmoothScrollView {
            details.padding(12)
        }
        .onDisappear { pending?.cancel(); pending = nil }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Vapor can’t verify the original tab from this pin.")
            if let review = offer {
                Button(pending == nil ? "Review current session" : "Checking session…") {
                    guard pending == nil else { return }
                    changed = false
                    pending = Task {
                        let opened = await review()
                        guard !Task.isCancelled else { return }
                        pending = nil
                        changed = !opened
                    }
                }
                .buttonStyle(VaporActionButtonStyle(variant: .secondary))
                .accessibilityIdentifier("vapor.mission.browser.review")
                .disabled(pending != nil)
                if changed {
                    Text("The session or pin changed. Check this Mission and try again.")
                        .accessibilityIdentifier("vapor.mission.browser.changed")
                }
            } else {
                Text("No matching session is available on this Mac.")
                    .accessibilityIdentifier("vapor.mission.browser.unavailable")
            }
        }
        .font(VaporFont.reading(13))
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // spec[ref view.browser.pin] spec[impl field.agent.visibility+2]
    private var offer: (@MainActor () async -> Bool)? {
        guard current(), let source, let panel, let tabs = page.tabs, let target = tab.target,
              tab.app == .browser, tab.isPinned, tab.id == "browser-" + target,
              let mission = model.current, FieldSubject(mission) == page.subject,
              let show = source.review(mission, target) else { return nil }
        func selected() -> Bool {
            !Task.isCancelled && current() && model.screen == .detail && model.answerReview == nil &&
                model.current == mission && !page.folded && !page.saving && !page.choosingApp &&
                page.tab == tab && page.tabs == tabs && tabs.tabs.contains(tab)
        }
        return {
            guard selected(), await source.refresh(mission), selected(),
                  let fresh = try? await panel.read(page.subject), selected() else { return false }
            guard fresh == tabs else {
                page.apply(fresh)
                return false
            }
            return show()
        }
    }
}
#endif
