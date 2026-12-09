import SwiftUI
import VaporMacCore
import VaporUI

/// The speech control at the right end of the prompt's control row: a large muted
/// microphone with its shortcut beneath it. While listening or paused it widens leftward in
/// place: listening shows the level and elapsed time around a pause control, and paused
/// shows Resume, the largest control in the row, then the elapsed time and Done.
struct SpeechControlButton: View {
    static let diameter: CGFloat = 36

    let control: SpeechControl
    /// A line beside the idle control, such as what to do after granting microphone access.
    var hint: String? = nil
    /// The newest 50 ms microphone peaks, 0 to 1.
    let levels: [Float]
    let isEnabled: Bool
    let onPress: () -> Void
    let onFinish: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            Group {
                if control.phase == .listening {
                    // Only a listening clock advances, so only it redraws each second.
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        bar(at: context.date)
                    }
                } else {
                    bar(at: Date())
                }
            }
            .frame(height: Self.diameter)
            Text(SpeechControlWords.shortcutSymbols)
                .font(VaporFont.regular(10))
                .foregroundStyle(VaporTheme.inkSubtle)
                .frame(height: 14)
                .accessibilityHidden(true)
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: control.phase)
    }

    @ViewBuilder
    private func bar(at now: Date) -> some View {
        switch control.phase {
        case .listening:
            listening(at: now)
        case .paused:
            paused(at: now)
        case .arming:
            starting(at: now)
        case .idle, .processing, .failed:
            HStack(spacing: 8) {
                if control.phase == .idle, let hint {
                    Text(hint)
                        .font(VaporFont.regular(12))
                        .foregroundStyle(VaporTheme.inkMuted)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 220, alignment: .trailing)
                        .multilineTextAlignment(.trailing)
                }
                idle(at: now)
            }
        }
    }

    private func idle(at now: Date) -> some View {
        Button(action: onPress) {
            VaporGlyphIcon(glyph: control.phase == .failed ? .warning : .mic, size: 17)
                .foregroundStyle(glyphColor)
                .frame(width: Self.diameter, height: Self.diameter)
                .background(Circle().fill(VaporTheme.fieldBg))
                .overlay(Circle().strokeBorder(VaporTheme.ruleSubtle, lineWidth: 0.5))
                .opacity(control.phase == .processing ? 0.6 : 1)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled || control.phase == .processing)
        .onHover { isHovered = $0 }
        .help(SpeechControlWords.idleTooltip)
        .modifier(SpeechAccessibility(control: control, now: now))
    }

    private func listening(at now: Date) -> some View {
        Button(action: onPress) {
            HStack(spacing: 8) {
                Text(SpeechControlWords.clock(control.elapsed(at: now)))
                    .font(VaporFont.regular(12))
                    .monospacedDigit()
                    .foregroundStyle(VaporTheme.ink)
                ZStack {
                    Circle().strokeBorder(VaporTheme.ruleSubtle, lineWidth: 2)
                    Circle()
                        .trim(from: 0, to: CGFloat(min(1, max(0.04, level))))
                        .stroke(VaporTheme.accent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    VaporGlyphIcon(glyph: .pause, size: 14)
                        .foregroundStyle(VaporTheme.ink)
                }
                .frame(width: 28, height: 28)
            }
            .padding(.leading, 12)
            .padding(.trailing, 4)
            .frame(height: Self.diameter)
            .background(Capsule().fill(VaporTheme.fieldBg))
            .overlay(Capsule().strokeBorder(VaporTheme.accent.opacity(0.5), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("Pause (⇧⌘C or Escape)")
        .modifier(SpeechAccessibility(control: control, now: now))
    }

    /// Shown from the press until the microphone opens, the permission alert included.
    /// A press here cancels the start.
    private func starting(at now: Date) -> some View {
        Button(action: onPress) {
            HStack(spacing: 6) {
                VaporGlyphIcon(glyph: .mic, size: 15)
                Text(SpeechControlWords.starting)
                    .font(VaporFont.regular(12))
            }
            .foregroundStyle(VaporTheme.inkMuted)
            .padding(.horizontal, 12)
            .frame(height: Self.diameter)
            .background(Capsule().fill(VaporTheme.fieldBg))
            .overlay(Capsule().strokeBorder(VaporTheme.ruleSubtle, lineWidth: 0.5))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("Cancel (⇧⌘C)")
        .modifier(SpeechAccessibility(control: control, now: now))
    }

    private func paused(at now: Date) -> some View {
        HStack(spacing: 6) {
            Button(action: onPress) {
                HStack(spacing: 6) {
                    VaporGlyphIcon(glyph: .mic, size: 15)
                    Text("Resume")
                        .font(VaporFont.bold(12.5))
                }
                .foregroundStyle(VaporTheme.panelBg)
                .padding(.horizontal, 14)
                .frame(height: Self.diameter)
                .background(Capsule().fill(VaporTheme.accent))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(!isEnabled)
            .help("Resume (⇧⌘C)")
            .modifier(SpeechAccessibility(control: control, now: now))
            Text(SpeechControlWords.clock(control.elapsed(at: now)))
                .font(VaporFont.regular(12))
                .monospacedDigit()
                .foregroundStyle(VaporTheme.inkMuted)
                .accessibilityHidden(true)
            Button(action: onFinish) {
                VaporGlyphIcon(glyph: .check, size: 13)
                    .foregroundStyle(VaporTheme.inkMuted)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Done")
            .accessibilityLabel("Done")
            .accessibilityIdentifier("vapor.dispatch.speech.done")
        }
    }

    private var level: Float {
        levels.last ?? 0
    }

    private var glyphColor: Color {
        if control.phase == .failed { return VaporTheme.err }
        return isHovered && isEnabled ? VaporTheme.ink : VaporTheme.inkMuted
    }
}

/// The control's label says what a press does, its value says the state and time, and its
/// help names the shortcut. The level is decorative.
private struct SpeechAccessibility: ViewModifier {
    let control: SpeechControl
    let now: Date

    func body(content: Content) -> some View {
        content
            .accessibilityLabel(SpeechControlWords.label(control))
            .accessibilityValue(SpeechControlWords.value(control, at: now))
            .accessibilityHint(SpeechControlWords.shortcutSpoken)
            .accessibilityIdentifier("vapor.dispatch.dictate")
    }
}
