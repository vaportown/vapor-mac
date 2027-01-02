// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import SwiftUI
import UIKit
import VaporMacCore
import VaporUI

// spec[impl platform.launch.mvp]
@main
struct VaporIOSApp: App {
    @UIApplicationDelegateAdaptor(PushNotificationDelegate.self) private var pushDelegate
    @State private var readerMode: Bool
    @State private var owner: IOSPoolStore?

    init() {
        let restricted = IOSReviewedSessions.isSelected
        _readerMode = State(initialValue: restricted)
        _owner = State(initialValue: restricted ? nil : Self.makeOwner())
        VaporFontRegistry.setAvailable(
            regular: UIFont(name: VaporFontRegistry.regularPostScriptName, size: 12) != nil,
            bold: UIFont(name: VaporFontRegistry.boldPostScriptName, size: 12) != nil
        )
    }

    private static func makeOwner() -> IOSPoolStore {
        #if DEBUG
        if let raw = ProcessInfo.processInfo.environment["VAPOR_IOS_PREVIEW_SCENARIO"] {
            guard let scenario = IOSPreviewScenario(rawValue: raw) else {
                preconditionFailure("Unknown iOS preview scenario")
            }
            return IOSPoolStore(preview: scenario)
        }
        #endif
        IOSTelemetry.configure()
        return IOSPoolStore()
    }

    var body: some Scene {
        WindowGroup {
            #if DEBUG && targetEnvironment(simulator)
            if #available(iOS 26, *), owner?.isPreview == true, IOSPreviewScenario.current == .browserTab {
                IOSTabPreview()
            } else {
                workspace
            }
            #else
            workspace
            #endif
        }
    }

    @ViewBuilder private var workspace: some View {
        if readerMode {
            IOSReviewedSessions {
                IOSReviewedSessions.isSelected = false
                owner = Self.makeOwner()
                readerMode = false
            }
        } else if let owner {
            IOSOwnerWindow(store: owner, pushDelegate: pushDelegate) {
                IOSReviewedSessions.isSelected = true
                if !owner.isPreview {
                    IOSPlaceMonitor.shared.reset()
                    PhoneAvailability.shared.monitor(false)
                }
                pushDelegate.leaveWorkspace()
                owner.handleSceneDidEnterBackground()
                self.owner = nil
                readerMode = true
            }
        }
    }
}

/// A compact New session can temporarily expand over the tab bar.
/// SwiftUI restores the default when the editor or the account leaves.
struct IOSExpandedWriting: PreferenceKey {
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

private struct IOSOwnerWindow: View {
    let store: IOSPoolStore
    let pushDelegate: PushNotificationDelegate
    let openReviewedSessions: () -> Void
    @State private var publicWorkflow: String?
    @State private var expandedWriting = false
    @State private var localApps = NativeAppsModel()
    @State private var showLocalApps = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize

    private var acceptsInput: Bool {
        #if DEBUG && targetEnvironment(simulator)
        if store.isPreview, let scenario = IOSPreviewScenario.current {
            if let mission = scenario.missionScene { return mission.acceptsInput }
            if scenario == .onboarding {
                return ProcessInfo.processInfo.environment["VAPOR_IOS_TEST_DESKTOP_HELP"] == "1"
            }
            return [.sessionRowActions, .sessionAlert, .compactPrompt, .sessionArchive, .forumInlinePanel, .forumDocuments, .forumWorkflow,
                    .transcriptDocument, .accessRetry, .savedMacs].contains(scenario)
        }
        #endif
        return !store.isPreview
    }

    var body: some View {
        Group {
            if store.updateRequired {
                IOSUpdateRequiredView()
            } else if !store.isSignedIn {
                unsignedPage
            } else {
                mainTabView
                    .environment(\.vaporReadingStyle, VaporReadingStyle(
                        headingSize: IOSHomeStyle.title, title: IOSHomeStyle.reading,
                        body: IOSHomeStyle.label, detail: IOSHomeStyle.detail,
                        largeText: typeSize.isAccessibilitySize
                    ))
            }
        }
        .onPreferenceChange(IOSExpandedWriting.self) { expandedWriting = $0 }
        .modifier(IOSWindowTooltips())
        .environment(\.panelSizes, store.panelSizes)
        .onChange(of: store.updateRequired || !store.isSignedIn) { _, restricted in
            if restricted { store.navigation.endMission() }
        }
        .alert("Mission reminder", isPresented: Binding(
            get: { !store.isPreview && store.isSignedIn && IOSPlaceMonitor.shared.commandResult != nil },
            set: { if !$0 { IOSPlaceMonitor.shared.commandResult = nil } }
        )) {
            Button("OK") { IOSPlaceMonitor.shared.commandResult = nil }
        } message: {
            Text(IOSPlaceMonitor.shared.commandResult ?? "")
        }
        .overlay { IOSTelemetryPrompt() }
        .onOpenURL { url in
            if PublicWorkflowSelection.isReference(url) {
                publicWorkflow = url.absoluteString
            } else {
                store.openWorkspaceURL(url)
            }
        }
        .publicWorkflowNavigation(externalLink: $publicWorkflow)
        .onReceive(NotificationCenter.default.publisher(for: .vaporPairedWorkspaceSuspended).receive(on: RunLoop.main)) {
            store.handleReplicaSuspension($0)
        }
        .vaporAppearance()
        .tint(VaporTheme.accent)
        .allowsHitTesting(acceptsInput)
        .onAppear {
            pushDelegate.store = store
            store.handleSceneBecameActive()
        }
        .onChange(of: store.isSignedIn) { _, signedIn in
            showLocalApps = false
            if signedIn { store.refreshNotifications(.inspect) }
        }
        .task {
            #if DEBUG
            if store.isPreview {
                try? await Task.sleep(for: .milliseconds(400))
                IOSPreview.writeCheckpoint(store)
            }
            #endif
        }
        .vaporPhoneAvailability(scenePhase: scenePhase, signedIn: store.isSignedIn, preview: store.isPreview) {
            PhoneAvailability.shared.monitor($0)
        }
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .active:
                if store.isSignedIn && !store.isPreview { IOSPlaceMonitor.shared.reconcile() }
                store.handleSceneBecameActive()
                TelemetryController.shared.becameActive()
            case .background:
                store.handleSceneDidEnterBackground()
            default:
                break
            }
        }
    }

    @ViewBuilder private var unsignedPage: some View {
        #if DEBUG
        if store.isPreview {
            if showLocalApps || IOSPreviewScenario.current == .appsEmpty {
                IOSAppsPreview(store: store, close: { showLocalApps = false })
            } else {
                OnboardingSignInView(store: store) { showLocalApps = true }
            }
        } else { localStart }
        #else
        localStart
        #endif
    }

    @ViewBuilder private var localStart: some View {
        if showLocalApps {
            NativeAppsPage(model: localApps) { showLocalApps = false }
        } else {
            OnboardingSignInView(store: store) { showLocalApps = true }
        }
    }

    private var mainTabView: some View {
        let selected: VaporSurfaceTab = switch store.selectedTab {
        case .tasks: .sessions
        case .pool: .pool
        case .forum: .forum
        case .apps, .settings, .hosts: .settings
        }
        return VStack(spacing: 0) {
            GeometryReader { geometry in
                // Wide (iPad, a wide window): the Mac window's layout, the session list with
                // another pane beside it. Narrow: one tab at a time.
                let wide = VaporAppCoreBridge.shared.viewportClass(widthPoints: Double(geometry.size.width)) == .regular
                if store.navigation.mission != nil ||
                    store.selectedTab.showsSessionList(wide: wide, hasHosts: !store.state.hosts.isEmpty) {
                    tasksView
                } else {
                    pane(store.selectedTab)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            #if DEBUG && targetEnvironment(simulator)
            if store.isPreview, IOSPreviewScenario.current == .sessionAlert {
                IOSPreview.SessionAlertControl()
            }
            #endif
            if !expandedWriting {
                let counts = store.sessionActivity.counts
                IOSTabBar(selected: selected, sessions: counts.sessions, needsYou: counts.needsYou) { tab in
                    let destination: CompanionTab = switch tab {
                    case .sessions: .tasks
                    case .pool: .pool
                    case .forum: .forum
                    case .apps: .apps
                    case .settings: .settings
                    }
                    store.navigate(.tab(destination))
                }
            }
        }
        .background(VaporTheme.panelBg)
        .vaporSessionSlots(tasks: store.state.filteredTasks, client: store.isPreview ? nil : store.client, hostId: store.state.selectedHostId)
    }

    @ViewBuilder
    private var tasksView: some View {
        #if DEBUG
        if store.isPreview, let scene = IOSPreviewScenario.current?.missionScene {
            MissionJourneyView(scene) { valid in IOSPreview.writeCheckpoint(store, missionReady: valid) }
        } else { IOSSessionsView(store: store, otherPane: { AnyView(pane($0)) }) }
        #else
        IOSSessionsView(store: store, otherPane: { AnyView(pane($0)) })
        #endif
    }

    @ViewBuilder
    private func pane(_ tab: CompanionTab) -> some View {
        switch tab {
        case .tasks: EmptyView()
        case .pool: IOSPoolView(store: store)
        case .hosts: IOSHostsView(store: store)
        case .forum: IOSForumPage(store: store).id(store.forumSelection.visit)
        case .apps:
            let close = { store.navigate(.tab(.settings)) }
            #if DEBUG
            if store.isPreview { IOSAppsPreview(store: store, close: close) }
            else { NativeAppsPage(model: localApps, account: store.spacesAccount, close: close) }
            #else
            NativeAppsPage(model: localApps, account: store.spacesAccount, close: close)
            #endif
        case .settings:
            IOSSettingsView(store: store, openReviewedSessions: openReviewedSessions)
        }
    }
}

/// Each scene measures and draws tooltips against its own window.
private struct IOSWindowTooltips: ViewModifier {
    @State private var coordinator = VaporOverlayCoordinator()

    func body(content: Content) -> some View {
        content
            .environment(coordinator)
            .overlay { VaporMenuOverlayHost(coordinator: coordinator).allowsHitTesting(false) }
    }
}
