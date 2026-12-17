// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG && targetEnvironment(simulator)
import SwiftUI

@available(iOS 26, *)
struct IOSTabPreview: View {
    @Environment(\.scenePhase) private var scene
    @State private var session: IOSTabSession?

    var body: some View {
        Group {
            if let session {
                IOSTabSheet(session: session, hostName: "Studio", online: true)
            } else {
                Color.clear
            }
        }
        .task(id: scene) {
            // Pair only after simulated launch has finished. An inactive scene cancels a pending view.
            guard scene == .active, session == nil else { return }
            do {
                let fixture = try TabFixture(streaming: true, previewClock: .init())
                // Match the streaming session tests. Prepare the simulated Mac's
                // first page and cold JPEG codec before the link deadline starts.
                try await fixture.prepareFirstFrame()
                guard !Task.isCancelled, scene == .active, session == nil else { return }
                let model = IOSTabSession(fixture.actions())
                session = model
                model.scan()
                model.scanned(try fixture.invitation())
            } catch {
                preconditionFailure("Cannot start the tab fixture")
            }
        }
    }
}
#endif
