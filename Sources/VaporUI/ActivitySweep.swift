// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

/// One foreground pass behind the selected title or the phone's activity
/// label. The text keeps its own color, size, hit target, and accessible name.
// spec[impl session.live.activity] spec[impl ui.motion.reduced]
public struct ActivitySweep: ViewModifier {
    private let sample: ActivitySweepState?
    private let controller: VaporScrollController?
    private var motion = VaporMotion.Activity()
    #if os(macOS)
    private let title: String?
    #endif

    public init(task: TaskRecord, active: Bool, controller: VaporScrollController? = nil) {
        sample = active ? ActivitySweepState(task: task, active: true) : nil
        self.controller = controller
        #if os(macOS)
        title = active ? TaskPresentation.title(task) : nil
        #endif
    }

    public func body(content: Content) -> some View {
        content.background {
            if let sample, let animation = motion.pass {
                Background(sample: sample, controller: controller, animation: animation)
                    #if os(macOS)
                    // Renaming replaces only the background's baseline.
                    .id(title)
                    #endif
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .transition(.identity)
            }
        }
    }

    /// The native clip can move without a SwiftUI layout pass. Cancel only
    /// the moving band on the first scroll event, leaving the label in place.
    @MainActor @Observable final class Playback {
        var pass: UUID?
    }

    private struct Background: View {
        let sample: ActivitySweepState
        let controller: VaporScrollController?
        let animation: Animation
        @State private var playback = Playback()

        var body: some View {
            GeometryReader { geometry in
                let frame = geometry.frame(in: .named(VaporScrollController.documentSpace))
                Color.clear
                    .onChange(of: sample) { previous, next in
                        let now = UInt64(max(0, Date.now.timeIntervalSince1970))
                        if playback.pass != nil {
                            if !next.canContinue(previous: previous, now: now) { playback.pass = nil }
                        } else if next.shouldPlay(previous: previous, now: now),
                                  controller?.allowsSweep(in: frame) ?? true {
                            controller?.sweep?.pass = nil
                            controller?.sweep = playback
                            playback.pass = UUID()
                        }
                    }
                if let pass = playback.pass {
                    Band(width: geometry.size.width, animation: animation) {
                        if playback.pass == pass { playback.pass = nil }
                    }
                    .onChange(of: frame) { _, rect in
                        if controller?.allowsSweep(in: rect) == false { playback.pass = nil }
                    }
                    .transition(.identity)
                }
            }
            .clipped()
            .onDisappear { playback.pass = nil }
        }
    }

    private struct Band: View {
        let width: CGFloat
        let animation: Animation
        let finish: () -> Void
        @State private var moved = false

        var body: some View {
            let band = width * VaporMotion.activityBand
            let edge = VaporTheme.ink.opacity(0)
            LinearGradient(colors: [edge, VaporTheme.ink.opacity(VaporMotion.activityOpacity), edge],
                           startPoint: .leading, endPoint: .trailing)
                .frame(width: band)
                .offset(x: moved ? width : -band)
                .onAppear {
                    withAnimation(animation, completionCriteria: .removed) { moved = true } completion: { finish() }
                }
        }
    }
}

/// Fade into the host's switch status. Show a request or a failure immediately.
// spec[impl session.switch.shown] spec[impl ui.motion.reduced]
public struct SessionSwitchTransition: ViewModifier {
    private let switching: Bool
    private var motion = VaporMotion.Activity()

    public init(switching: Bool) {
        self.switching = switching
    }

    public func body(content: Content) -> some View {
        content.contentTransition(.opacity)
            .animation(switching ? motion.animation(VaporMotion.micro) : nil, value: switching)
    }
}

/// A mounted message can receive one confirmation. Opening a receipt or
/// returning to a hidden editor establishes a baseline without a flash.
// spec[impl session.live.outcome] spec[impl session.live.retry] spec[impl ui.motion.reduced]
public struct SubmissionTint: ViewModifier {
    private let receipt: String?
    private let active: Bool
    private var motion = VaporMotion.Activity()

    public init(receipt: String?, active: Bool = true) {
        self.receipt = receipt
        self.active = active
    }

    public func body(content: Content) -> some View {
        content.background {
            if active, let fade = motion.animation(.easeOut(duration: VaporMotion.confirmationDuration)) {
                Confirmation(receipt: receipt, fade: fade)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .transition(.identity)
            }
        }
    }

    private struct Confirmation: View {
        let receipt: String?
        let fade: Animation
        @State private var event: String?

        var body: some View {
            Color.clear
                .onChange(of: receipt) { _, next in event = next }
                .background {
                    if let event, event == receipt {
                        Tint(fade: fade).id(event).transition(.identity)
                    }
                }
                .onDisappear { event = nil }
        }
    }

    private struct Tint: View {
        let fade: Animation
        @State private var shown = true

        var body: some View {
            RoundedRectangle(cornerRadius: 4)
                .fill(VaporTheme.ok.opacity(shown ? VaporMotion.confirmationOpacity : 0))
                .onAppear { withAnimation(fade) { shown = false } }
        }
    }
}
