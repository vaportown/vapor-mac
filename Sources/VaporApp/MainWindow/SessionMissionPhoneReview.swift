// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

struct SessionMissionPhoneReview: View {
    let link: SessionMissionPhone
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let code = link.code, let image = ShareChapterHistory.render(code) {
                HStack(spacing: 12) {
                    Image(decorative: image, scale: 1).resizable().interpolation(.none)
                        .frame(width: 132, height: 132)
                    Text("On iPhone, open this session and choose Review Mission with Mac. Scan within two minutes. You’ll approve the action here.")
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if let outcome = link.outcome {
                Text(status(outcome)).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("vapor.session.mission.phone.result")
            } else if link.ended {
                Text("The phone connection ended. Check this Mission before trying again.")
            } else if link.saving {
                Text("Checking the session…")
            } else if !link.match.isEmpty {
                Text(verbatim: "Compare on iPhone · " + link.match)
                    .font(VaporFont.code(13))
                    .accessibilityIdentifier("vapor.session.mission.phone.match")
                if let request = link.request {
                    if let text = request.text {
                        Text("Review this entire prompt. New work can use your harness and fuel.")
                        VaporSmoothScrollView {
                            Text(verbatim: text)
                                .font(VaporFont.code(13))
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(height: 112)
                    } else {
                        Text("Keep the running session and its history in this Mission. No new work starts.")
                    }
                    HStack {
                        Button("Decline") { link.answer(false, for: request) }
                            .accessibilityIdentifier("vapor.session.mission.phone.decline")
                        Button(request.text == nil ? "Keep as Mission" : "Queue prompt") {
                            link.answer(true, for: request)
                        }
                        .buttonStyle(VaporActionButtonStyle(variant: .accent, compact: true))
                        .accessibilityIdentifier("vapor.session.mission.phone.allow")
                    }
                } else {
                    Text("Waiting for the iPhone to request an action…")
                }
            } else {
                Text("Preparing a private connection…")
            }
            if link.request == nil {
                Button(link.ended ? "Done" : "Stop sharing", action: close)
                    .accessibilityIdentifier("vapor.session.mission.phone.close")
            }
        }
        .font(VaporFont.reading(12))
        .privacySensitive()
        .task { await link.start() }
        .onChange(of: link.sameVisit) { _, current in
            if !current { link.stop(); close() }
        }
        .onDisappear { link.stop() }
    }

    private func status(_ value: NearbySessionMission.State) -> String {
        switch value {
        case .kept: "Session kept. No new work started."
        case .queued: "Prompt queued."
        case .waiting: "Waiting for a free slot."
        case .started: "Work started."
        case .stopped: "The prompt stopped before launch."
        case .changed: "The session or Mission changed. Refresh before reviewing again."
        case .declined: "Request declined."
        case .unconfirmed: "Result unknown. Check this Mission before sending again."
        }
    }
}
