// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporViewport

// A hosting controller lays out the whole document. A row's onAppear says
// nothing about whether a person has reached it. Measure the footer against
// the native clip instead, without publishing scroll offsets to SwiftUI.
@MainActor
private struct PageMarker {
    let id: AnyHashable?
    let action: @MainActor () -> Void
}

#if os(macOS)
extension PageMarker: NSViewRepresentable {
    func makeNSView(context: Context) -> VaporPageBoundary { VaporPageBoundary(frame: .zero) }

    func updateNSView(_ view: VaporPageBoundary, context: Context) {
        view.update(id: context.environment.isEnabled ? id : nil, action: action)
    }

    static func dismantleNSView(_ view: VaporPageBoundary, coordinator: ()) {
        view.update(id: nil, action: {})
    }
}
#elseif os(iOS)
extension PageMarker: UIViewRepresentable {
    func makeUIView(context: Context) -> VaporPageBoundary { VaporPageBoundary(frame: .zero) }

    func updateUIView(_ view: VaporPageBoundary, context: Context) {
        view.update(id: context.environment.isEnabled ? id : nil, action: action)
    }

    static func dismantleUIView(_ view: VaporPageBoundary, coordinator: ()) {
        view.update(id: nil, action: {})
    }
}
#endif

// spec[impl ui.surfaces.shared]
public extension View {
    /// Request another page near this control. A nil cursor leaves the
    /// keyboard and VoiceOver fallback usable without repeating a failed read.
    @MainActor
    func vaporLoadMore(id: AnyHashable?, action: @escaping @MainActor () -> Void) -> some View {
        background {
            PageMarker(id: id, action: action)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

/// Keep retry and progress at the end of the loaded rows. Readers remain
/// interactive during a slow request, and a failed request needs a fresh action.
public struct VaporPageFooter: View {
    private let title: String
    private let id: AnyHashable?
    private let loading: Bool
    private let error: String?
    private let action: @MainActor () -> Void
    private let onApproach: @MainActor () -> Void
    @State private var restingHeight: CGFloat = 0

    public init(_ title: String, id: AnyHashable?, loading: Bool = false, error: String? = nil,
                onApproach: (@MainActor () -> Void)? = nil,
                action: @escaping @MainActor () -> Void) {
        self.title = title
        self.id = id
        self.loading = loading
        self.error = error
        self.onApproach = onApproach ?? action
        self.action = action
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let error {
                Text(verbatim: error)
                    .font(VaporFont.regular(12)).foregroundStyle(VaporTheme.warn)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if loading {
                Text("Loading…").font(VaporFont.regular(12)).foregroundStyle(VaporTheme.inkMuted)
                    .accessibilityIdentifier("vapor.pagination.loading")
            } else {
                Button(error == nil ? title : "Retry", action: action)
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                    .accessibilityHint(error == nil ? "Loads more as you scroll" : title)
                    .vaporLoadMore(id: error == nil ? id : nil, action: onApproach)
            }
        }
        // A retry replaces a two-line error and button with one short
        // status. Keep that space until rows arrive to avoid clamping the
        // native scroll position while the user is at the bottom.
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            if !loading { restingHeight = height }
        }
        .frame(minHeight: loading ? restingHeight : nil, alignment: .topLeading)
    }
}

public extension VaporPageFooter {
    /// Growing a local list uses the same trigger and fallback as a host read.
    init(_ title: String, limit: Binding<Int>, step: Int) {
        let shown = limit.wrappedValue
        self.init(title, id: shown) {
            guard limit.wrappedValue == shown else { return }
            limit.wrappedValue += step
        }
    }
}

/// Scope one asynchronous read to the visible cursor. Replacing the search,
/// leaving the list or advancing the cursor cancels this task. A failed read
/// keeps the rows in place and requires an explicit retry.
public struct VaporNextPage<Cursor: Hashable>: View {
    let title: String
    let cursor: Cursor
    let failure: String
    let automatic: Bool
    let action: @MainActor () async throws -> Void

    public init(_ title: String, id: Cursor, failure: String, automatic: Bool = true,
                action: @escaping @MainActor () async throws -> Void) {
        self.title = title
        cursor = id
        self.failure = failure
        self.automatic = automatic
        self.action = action
    }

    public var body: some View {
        Reader(page: self).id(cursor)
    }

    private struct Reader: View {
        let page: VaporNextPage
        @State private var request: UUID?
        @State private var failed = false
        @State private var consumed = false

        var body: some View {
            VaporPageFooter(page.title, id: page.automatic && !consumed ? page.cursor : nil,
                            loading: request != nil, error: failed ? page.failure : nil) {
                guard request == nil else { return }
                failed = false
                consumed = true
                request = UUID()
            }
            .task(id: request) {
                guard let current = request else { return }
                do {
                    try await page.action()
                } catch {
                    if !Task.isCancelled, request == current { failed = true }
                }
                if !Task.isCancelled, request == current { request = nil }
            }
        }
    }
}
