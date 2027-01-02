// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import SwiftUI
import VaporMacCore

// MARK: - Shared Host Badge & Multi-Host Filter Bar

public struct VaporHostBadge: View {
    public let name: String
    public var online: Bool?

    public init(name: String, online: Bool? = nil) {
        self.name = name
        self.online = online
    }

    public var body: some View {
        HStack(spacing: 4) {
            if let online {
                Circle()
                    .fill(online ? VaporTheme.ok : VaporTheme.inactiveInk)
                    .frame(width: 5.5, height: 5.5)
            }
            Text(name)
                .font(VaporFont.regular(11))
                .foregroundStyle(VaporTheme.inkMuted)
                .lineLimit(1)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(VaporTheme.fieldBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(VaporTheme.rule, lineWidth: 0.5)
        )
    }
}

/// iOS host picker. Its horizontal SwiftUI `ScrollView` is the native iOS surface; Mac
/// surfaces must use `VaporSmoothScrollView` and the custom menu triggers instead.
@available(macOS, unavailable)
public struct VaporHostFilterBar: View {
    public let hosts: [HostSummary]
    public let selectedHostId: String?
    private let showsAvailability: Bool
    public let onSelect: (String?) -> Void

    public init(
        hosts: [HostSummary],
        selectedHostId: String?,
        showsAvailability: Bool = true,
        onSelect: @escaping (String?) -> Void
    ) {
        self.hosts = hosts
        self.selectedHostId = selectedHostId
        self.showsAvailability = showsAvailability
        self.onSelect = onSelect
    }

    #if os(iOS)
    // Keep the row at 56 points and the buttons above 44 even at fractional screen coordinates.
    private static let spacing: CGFloat = 8, inset: CGFloat = 16, fontSize: CGFloat = 12.5, pillInset: CGFloat = 12
    private static let pillHeight: CGFloat = 46, verticalInset: CGFloat = 5, radius: CGFloat = 8
    #else
    private static let spacing: CGFloat = 6, inset: CGFloat = 10, fontSize: CGFloat = 11.5, pillInset: CGFloat = 9
    private static let pillHeight: CGFloat = 0, verticalInset: CGFloat = 6, radius: CGFloat = 7
    #endif

    public var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Self.spacing) {
                filterPill(title: "All computers", online: nil, isSelected: selectedHostId == nil) {
                    onSelect(nil)
                }

                ForEach(hosts, id: \.identityKey) { host in
                    filterPill(
                        title: host.name,
                        online: showsAvailability ? host.online : nil,
                        isSelected: SessionIdentity.same(selectedHostId, host.hostId)
                    ) {
                        onSelect(host.hostId)
                    }
                }
            }
            .padding(.horizontal, Self.inset)
            .padding(.vertical, Self.verticalInset)
        }
    }

    private func filterPill(
        title: String,
        online: Bool?,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            action()
            // The All computers pill is a choice too, even though its host ID is nil.
            VaporHaptics.selectionChanged(from: isSelected, to: true)
        } label: {
            HStack(spacing: 5) {
                if let online {
                    Circle()
                        .fill(online ? VaporTheme.ok : VaporTheme.inactiveInk)
                        .frame(width: 6, height: 6)
                }
                Text(title)
                    .font(isSelected ? VaporFont.bold(Self.fontSize) : VaporFont.regular(Self.fontSize))
                    .foregroundStyle(isSelected ? VaporTheme.ink : VaporTheme.inkMuted)
                    .lineLimit(1)
            }
            .padding(.horizontal, Self.pillInset)
            .padding(.vertical, Self.pillHeight > 0 ? 0 : 5)
            .frame(minHeight: Self.pillHeight > 0 ? Self.pillHeight : nil)
            .background(
                RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
                    .fill(isSelected ? VaporTheme.tabActiveBg : VaporTheme.fieldBg)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(isSelected ? VaporTheme.focusRing : VaporTheme.rule, lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(online.map { $0 ? "Online" : "Offline" } ?? "")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Shared Task Row Content

extension SessionDisplay {
    // spec[impl markdown.rich.shared]
    @MainActor @ViewBuilder
    package func rowText(_ value: String, task: TaskRecord, size: CGFloat = 11,
                         ink: Color = VaporTheme.ink, labelQuestion: Bool = true,
                         leading: @autoclosure () -> String = "", trailing: @autoclosure () -> String = "") -> some View {
        if let prose {
            VaporMarkdownPreview(prose.source, size: size, ink: ink,
                                 prefix: leading() + (labelQuestion || !task.needsYou ? prose.prefix : ""), suffix: trailing())
        } else if !task.needsYou, !reportsLanding, task.headline.isEmpty, value == task.prompt, !task.prompt.isEmpty {
            VaporMarkdownPreview(task.prompt, size: size, ink: ink)
        } else {
            Text(verbatim: value).font(VaporFont.regular(size))
        }
    }
}

/// Observe the shared clock only in the label that changes on each tick.
private struct SessionRowTimestamp: View {
    let updatedAt: UInt64
    let clock: @MainActor () -> UInt64

    var body: some View {
        Text(VaporTheme.relativeTime(since: updatedAt, nowSecs: clock()))
    }
}

/// Authored text shares a reading face across session and mission rows.
/// Keep literal output, controls and metadata in their own type roles.
public struct VaporReadingStyle: Sendable {
    let headingSize: CGFloat
    let title: CGFloat
    let body: CGFloat
    let detail: CGFloat
    let largeText: Bool

    public init(headingSize: CGFloat, title: CGFloat, body: CGFloat, detail: CGFloat, largeText: Bool) {
        self.headingSize = headingSize
        self.title = title
        self.body = body
        self.detail = detail
        self.largeText = largeText
    }

    @MainActor func heading(_ source: String, emphasized: Bool = false) -> some View {
        VaporMarkdownPreview(source, size: title, role: .prose)
            .fontWeight(emphasized ? .bold : .semibold)
            .foregroundStyle(VaporTheme.ink)
            .lineLimit(largeText ? 3 : 2)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct VaporReadingStyleKey: EnvironmentKey {
    static let defaultValue: VaporReadingStyle? = nil
}

public extension EnvironmentValues {
    var vaporReadingStyle: VaporReadingStyle? {
        get { self[VaporReadingStyleKey.self] }
        set { self[VaporReadingStyleKey.self] = newValue }
    }
}

public struct VaporTaskRowContent: View {
    /// Visual hints from the host's Home projection. These do not
    /// replace the task used by actions or affect row selection.
    public struct Layout: Sendable {
        public let context: String?
        public let emphasized: Bool
        public let excerptLines: Int

        public init(context: String?, emphasized: Bool, excerptLines: Int) {
            self.context = context
            self.emphasized = emphasized
            self.excerptLines = excerptLines
        }
    }

    private let layout: Layout?
    @Environment(\.vaporReadingStyle) private var reading
    public let task: TaskRecord
    private let clock: @MainActor () -> UInt64
    public var nowSecs: UInt64 { clock() }
    public var hostName: String?
    public var hideTimestamp: Bool
    private let activityIsCurrent: Bool
    public var compact: Bool
    public var modelDescriptor: TaskModelDescriptor?
    public var showProject: Bool
    public var projectSlot: Int?
    public var onAction: (@MainActor (String) -> Void)?

    public init(
        task: TaskRecord,
        nowSecs: UInt64,
        hostName: String? = nil,
        hideTimestamp: Bool = false,
        compact: Bool = false,
        modelDescriptor: TaskModelDescriptor? = nil,
        showProject: Bool = false,
        projectSlot: Int? = nil,
        onAction: (@MainActor (String) -> Void)? = nil
    ) {
        self.init(task: task, clock: { nowSecs }, hostName: hostName, hideTimestamp: hideTimestamp,
                  compact: compact, modelDescriptor: modelDescriptor, showProject: showProject,
                  projectSlot: projectSlot, onAction: onAction)
    }

    /// Read the shared time inside the timestamp view to keep the list independent of clock ticks.
    public init(
        task: TaskRecord,
        clock: @escaping @MainActor () -> UInt64,
        hostName: String? = nil,
        hideTimestamp: Bool = false,
        activityIsCurrent: Bool = true,
        layout: Layout? = nil,
        compact: Bool = false,
        modelDescriptor: TaskModelDescriptor? = nil,
        showProject: Bool = false,
        projectSlot: Int? = nil,
        onAction: (@MainActor (String) -> Void)? = nil
    ) {
        self.task = task
        self.clock = clock
        self.hostName = hostName
        self.hideTimestamp = hideTimestamp
        self.activityIsCurrent = activityIsCurrent
        self.layout = layout
        self.compact = compact
        self.modelDescriptor = modelDescriptor
        self.showProject = showProject
        self.projectSlot = projectSlot
        self.onAction = onAction
    }

    private var timestamp: some View {
        SessionRowTimestamp(updatedAt: task.updatedAtSecs, clock: clock)
            .font(VaporFont.regular(compact ? 11.5 : 12))
            .monospacedDigit()
            .foregroundStyle(VaporTheme.inkMuted)
            .opacity(hideTimestamp ? 0 : 1)
    }

    public var body: some View {
        let display = SessionDisplay(task)
        let large = reading?.largeText == true
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: compact ? 8 : 10) {
                if activityIsCurrent {
                    VaporSessionSlot(.sessionRowLeadingVisual, task: task,
                                     providerSlot: ProviderPaletteSlot.slot(for: task.provider).rawValue) {
                        VaporProviderBadge(provider: task.provider, compact: compact)
                    }
                } else {
                    VaporProviderBadge(provider: task.provider, compact: compact)
                }

                VStack(alignment: .leading, spacing: 2) {
                    VaporSessionSlot(.sessionRowTitle, task: task) {
                        if let reading {
                            reading.heading(display.titleSource, emphasized: layout?.emphasized == true)
                        } else {
                            VaporMarkdownPreview(display.titleSource, size: compact ? 12 : 13.5, role: compact ? .title : .heading)
                                .foregroundStyle(VaporTheme.ink)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    if let context = layout?.context {
                        Text(verbatim: context)
                            .font(VaporFont.regular(reading?.detail ?? 12))
                            .foregroundStyle(VaporTheme.secondaryInk)
                            .lineLimit(large ? nil : 2)
                            .truncationMode(.middle)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    VaporSessionSlot(.sessionRowMeta, task: task) {
                        let badges = large
                            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                            : AnyLayout(HStackLayout(spacing: 6))
                        badges {
                            if let modelDescriptor {
                                VaporModelTierBadge(descriptor: modelDescriptor, provider: task.provider)
                            }
                            if showProject, !task.project.isEmpty {
                                VaporProjectChip(name: task.project, slot: projectSlot)
                            }
                            if let location = SessionFacts.rowLocation(task, showingProject: showProject) {
                                Text(verbatim: location)
                                    .font(VaporFont.regular(reading?.detail ?? (compact ? 11 : 12)))
                                    .foregroundStyle(VaporTheme.inkMuted)
                                    .lineLimit(large ? nil : 1)
                                    .truncationMode(.middle)
                            }

                            if let hostName, !hostName.isEmpty {
                                VaporHostBadge(name: hostName)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if activityIsCurrent {
                    VaporSessionSlot(.sessionRowBadges, task: task)
                    VaporSessionSlot(.sessionRowTrailingActions, task: task, onAction: onAction)
                    if !large { timestamp }
                }
            }
            if large && activityIsCurrent && !hideTimestamp { timestamp }

            if let callout = callout(for: display) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        if compact {
                            Circle().fill(callout.color).frame(width: 5, height: 5)
                        }
                        Text(callout.label)
                            .font(compact ? VaporFont.regular(11) : VaporFont.bold(12))
                            .foregroundStyle(callout.color)
                    }

                    if !callout.body.isEmpty && callout.body != callout.label {
                        Group {
                            if task.state != .waiting, TaskPresentation.landingStatus(task) == callout.body {
                                Text(verbatim: callout.body).font(VaporFont.regular(compact ? 11.5 : 12))
                            } else {
                                display.rowText(callout.body, task: task, size: reading?.body ?? (compact ? 11.5 : 12),
                                                ink: VaporTheme.ink.opacity(0.88), labelQuestion: false)
                            }
                        }
                            .foregroundStyle(VaporTheme.ink.opacity(0.88))
                            .lineLimit(large ? 4 : (layout?.excerptLines ?? 2))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, compact ? 9 : 10)
                .padding(.vertical, compact ? 7.5 : 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(VaporTheme.calloutBg)
                )
            }
        }
    }

    // spec[impl session.grid.activity]
    func callout(for display: SessionDisplay) -> (label: String, body: String, color: Color)? {
        guard activityIsCurrent else { return nil }
        if task.needsYou, let attention = task.attention {
            return (attention.kind.label, TaskPresentation.oneLine(attention.message), VaporTheme.warn)
        }
        if task.state != .waiting, let landing = TaskPresentation.landingStatus(task) {
            return ("Pull request", landing, VaporTheme.accent)
        }
        switch task.state {
        case .working:
            return (display.activity ?? "Working", display.status ?? "", VaporTheme.rexBlue)
        case .waiting, .failed, .launching:
            // spec[impl session.live.freshness]
            let headline = task.headline.trimmingCharacters(in: .whitespacesAndNewlines)
            let stale = TaskPresentation.isActivityHeadline(headline)
            if task.state == .launching {
                return headline.isEmpty || stale ? nil : ("Launching", headline, VaporTheme.rexBlue)
            }
            let body = headline.isEmpty ? task.prompt : (stale ? "" : headline)
            if task.state == .failed { return ("Session failed", body, VaporTheme.err) }
            let waiting = stale ? display.activity : nil
            return (waiting ?? "Waiting for input", body, VaporTheme.warn)
        case .idle, .exited, .unknown:
            return nil
        }
    }
}

// MARK: - Empty and offline cards

public struct VaporStatusCard<Actions: View>: View {
    public let title: String
    public let message: String
    public var dotColor: Color?
    @ViewBuilder public var actions: () -> Actions

    public init(
        title: String,
        message: String,
        dotColor: Color? = nil,
        @ViewBuilder actions: @escaping () -> Actions
    ) {
        self.title = title
        self.message = message
        self.dotColor = dotColor
        self.actions = actions
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                if let dotColor {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 7, height: 7)
                }
                Text(title)
                    .font(VaporFont.bold(13))
                    .foregroundStyle(VaporTheme.ink)
            }

            Text(message)
                .font(VaporFont.reading(12.5))
                .foregroundStyle(VaporTheme.inkMuted)
                .fixedSize(horizontal: false, vertical: true)

            actions()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(VaporTheme.calloutBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(VaporTheme.rule, lineWidth: 0.5)
        )
    }
}

public extension VaporStatusCard where Actions == EmptyView {
    init(title: String, message: String, dotColor: Color? = nil) {
        self.init(title: title, message: message, dotColor: dotColor) {
            EmptyView()
        }
    }
}


/// Groups related controls in a scrolling native page, including iOS Settings and the composer.
public struct VaporFormGroup<Content: View>: View {
    private let title: String?
    private let verticalInset: CGFloat
    private let spacing: CGFloat
    private let content: Content

    public init(_ title: String? = nil, verticalInset: CGFloat = 12, spacing: CGFloat = 10,
                @ViewBuilder content: () -> Content) {
        self.verticalInset = verticalInset
        self.spacing = spacing
        self.title = title
        self.content = content()
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            if let title { VaporSectionHeader(title) }
            content
        }
        .padding(.horizontal, 12)
        .padding(.vertical, verticalInset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(VaporTheme.fieldBg))
    }
}

extension View {
    /// Tapping the padding should focus the same editor as tapping the
    /// letters. Keep the gesture behind the field so selection still works.
    // spec[impl ui.focus.touch]
    func vaporFormField<Field: Hashable>(_ key: Field, focus: FocusState<Field?>.Binding,
                                         inset: CGFloat, radius: CGFloat) -> some View {
        textFieldStyle(.plain)
            .focused(focus, equals: key)
            .padding(inset)
            #if os(iOS)
            .frame(minHeight: 44)
            .background {
                RoundedRectangle(cornerRadius: radius).fill(VaporTheme.fieldBg)
                    .contentShape(Rectangle())
                    .onTapGesture { focus.wrappedValue = key }
                    .accessibilityHidden(true)
            }
            #else
            .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: radius))
            #endif
    }
}

#if os(iOS)
struct VaporFormKeyboard: View {
    let hide: () -> Void

    var body: some View {
        Button("Hide keyboard", action: hide)
            .buttonStyle(VaporActionButtonStyle(compact: true))
            .accessibilityIdentifier("vapor.form.hide-keyboard")
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.horizontal, 12)
    }
}
#endif
