// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import UIKit
import VaporMacCore
import VaporUI

@main
struct VaporIOSApp: App {
    @UIApplicationDelegateAdaptor(PushNotificationDelegate.self) private var pushDelegate
    @State private var readerMode: RestrictedSurface?
    @State private var owner: IOSPoolStore?

    init() {
        let selected = RestrictedSurface.selected
        _readerMode = State(initialValue: selected)
        _owner = State(initialValue: selected == nil ? Self.makeOwner() : nil)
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
            if let readerMode {
                switch readerMode {
                case .sessions: IOSReviewedSessions(returnToWorkspace: returnToWorkspace)
                case .notification: IOSReviewedNotification(returnToWorkspace: returnToWorkspace)
                }
            } else if let owner {
                IOSOwnerWindow(store: owner, pushDelegate: pushDelegate, openReader: { surface in
                    RestrictedSurface.selected = surface
                    pushDelegate.leaveWorkspace()
                    owner.handleSceneDidEnterBackground()
                    self.owner = nil
                    readerMode = surface
                })
            }
        }
    }

    private func returnToWorkspace() {
        RestrictedSurface.selected = nil
        owner = Self.makeOwner()
        readerMode = nil
    }
}

private enum RestrictedSurface {
    case sessions, notification
    private static let notificationKey = "vapor.notification.reviewed-mode"

    static var selected: Self? {
        get {
            if UserDefaults.standard.bool(forKey: Self.notificationKey) { return .notification }
            return IOSReviewedSessions.isSelected ? .sessions : nil
        }
        set {
            IOSReviewedSessions.isSelected = newValue == .sessions
            UserDefaults.standard.set(newValue == .notification, forKey: Self.notificationKey)
        }
    }
}

private struct IOSOwnerWindow: View {
    let store: IOSPoolStore
    let pushDelegate: PushNotificationDelegate
    let openReader: (RestrictedSurface) -> Void
    @Environment(\.scenePhase) private var scenePhase

    private var acceptsInput: Bool {
        #if DEBUG && targetEnvironment(simulator)
        if store.isPreview, let scenario = IOSPreviewScenario.current, [.sessionRowActions, .sessionArchive, .missionPassFuel, .forumInlinePanel].contains(scenario) { return true }
        #endif
        return !store.isPreview
    }

    var body: some View {
        Group {
            if store.updateRequired {
                IOSUpdateRequiredView()
            } else if !store.isSignedIn {
                OnboardingSignInView(store: store)
            } else {
                mainTabView
            }
        }
        .modifier(IOSWindowTooltips())
        .overlay { IOSTelemetryPrompt() }
        .onOpenURL { store.openWorkspaceURL($0) }
        .onReceive(NotificationCenter.default.publisher(for: .vaporPairedWorkspaceSuspended).receive(on: RunLoop.main)) {
            store.handleReplicaSuspension($0)
        }
        .vaporAppearance()
        .tint(VaporTheme.accent)
        .allowsHitTesting(acceptsInput)
        .onAppear {
            pushDelegate.store = store
            store.handleSceneBecameActive()
            if store.isSignedIn && !store.isPreview { pushDelegate.requestAuthorizationAndRegister() }
        }
        .onChange(of: store.isSignedIn) { _, signedIn in
            if signedIn && !store.isPreview { pushDelegate.requestAuthorizationAndRegister() }
        }
        .task {
            #if DEBUG
            if store.isPreview {
                try? await Task.sleep(for: .milliseconds(400))
                IOSPreview.writeCheckpoint(store)
            }
            #endif
        }
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .active:
                store.handleSceneBecameActive()
                TelemetryController.shared.becameActive()
            case .background:
                store.handleSceneDidEnterBackground()
            default:
                break
            }
        }
    }

    private var mainTabView: some View {
        let selected: VaporSurfaceTab = switch store.selectedTab {
        case .tasks: .sessions
        case .pool: .pool
        case .forum: .forum
        case .settings, .hosts: .settings
        }
        return VStack(spacing: 0) {
            GeometryReader { geometry in
                // Wide (iPad, a wide window): the Mac window's layout, the session list with
                // Pool, Forum or Settings beside it. Narrow: one tab at a time.
                if VaporAppCoreBridge.shared.viewportClass(widthPoints: Double(geometry.size.width)) == .regular {
                    tasksView
                } else {
                    switch store.selectedTab {
                    case .tasks: tasksView
                    default: pane(store.selectedTab)
                    }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            IOSTabBar(selected: selected, sessions: store.state.filteredTasks.filter { $0.state.isActive }.count,
                       needsYou: store.state.filteredTasks.filter(\.needsYou).count) { tab in
                switch tab {
                case .sessions:
                    // Sessions again closes the open session, as on the Mac.
                    if store.selectedTab == .tasks { store.inspectedTaskIdentity = nil }
                    store.selectedTab = .tasks
                case .pool: store.selectedTab = .pool
                case .forum: store.selectedTab = .forum
                case .settings: store.selectedTab = .settings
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
        } else { IOSTasksView(store: store, otherPane: { AnyView(pane($0)) }) }
        #else
        IOSTasksView(store: store, otherPane: { AnyView(pane($0)) })
        #endif
    }

    @ViewBuilder
    private func pane(_ tab: IOSTab) -> some View {
        switch tab {
        case .tasks: EmptyView()
        case .pool: IOSPoolView(store: store)
        case .hosts: IOSHostsView(store: store)
        case .forum: IOSForumPage(store: store).id(store.state.selectedHostId)
        case .settings:
            IOSSettingsView(store: store, onRequestPushRegister: pushDelegate.requestAuthorizationAndRegister, openReviewedSessions: { openReader(.sessions) },
                            openReviewedNotification: { openReader(.notification) })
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
