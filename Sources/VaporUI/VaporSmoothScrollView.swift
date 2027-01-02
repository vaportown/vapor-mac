// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif
import QuartzCore
import SwiftUI
import VaporViewport

private struct VaporViewportConcealedKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// A list that stays mounted behind the item a person opened from it.
    /// `accessibilityHidden` does not reach rows that the iPhone scroll view hosts in UIKit.
    public var vaporViewportConcealed: Bool {
        get { self[VaporViewportConcealedKey.self] }
        set { self[VaporViewportConcealedKey.self] = newValue }
    }
}

public typealias VaporPageMargin = VaporViewport.VaporPageMargin
typealias VaporScrollThumb = VaporViewport.VaporScrollThumb

public extension View {
    /// Keep local form state and scrolling while the foreground pane owns input.
    func vaporCovered(_ covered: Bool) -> some View {
        opacity(covered ? 0 : 1)
            .disabled(covered)
            .allowsHitTesting(!covered)
            .accessibilityHidden(covered)
            .transformEnvironment(\.vaporViewportConcealed) { $0 = $0 || covered }
    }

    func vaporPageMargin(_ margin: VaporPageMargin = .regular) -> some View {
        padding(.horizontal, margin.rawValue)
    }
}

/// The selected row's frame inside the session list, so the list can keep it in view.
public struct SelectedSessionFrameKey: PreferenceKey {
    public static let defaultValue: CGRect = .zero
    public static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next != .zero {
            value = next
        }
    }
}

/// A selected row can report its frame while UIKit still measures the previous page.
/// spec[impl session.grid.layout]
struct VaporRowReveal {
    var frame: CGRect = .zero

    mutating func measure(_ row: CGRect, requested: Bool) {
        guard !row.isEmpty, requested || !frame.isEmpty else { return }
        frame = row
    }

    mutating func take(in visible: CGRect, documentHeight: CGFloat, attached: Bool = true) -> CGFloat? {
        guard attached, !frame.isEmpty, !visible.isEmpty, documentHeight >= frame.maxY else { return nil }
        defer { frame = .zero }
        // Clamp the six-point margin at the document edges once the whole row fits.
        if frame.minY < visible.minY { return max(0, frame.minY - 6) }
        if frame.maxY > visible.maxY { return min(documentHeight, frame.maxY + 6) - visible.height }
        return nil
    }
}

// MARK: - Returning from a reader or editor

/// Keys are exact UTF-8 bytes within one list. Ambiguous rows fall back to
/// the previous absolute offset. Moving the native clip doesn't change
/// document-relative geometry or publish scrolling to SwiftUI.
private struct VaporListRowFrames: PreferenceKey {
    static let defaultValue: [Data: CGRect] = [:]
    static func reduce(value: inout [Data: CGRect], nextValue: () -> [Data: CGRect]) {
        value.merge(nextValue()) { _, _ in .zero }
    }
}

@MainActor
final class VaporListPosition {
    let controller = VaporScrollController()
    private var frames: [Data: CGRect] = [:]
    private var anchor: (id: Data, top: CGFloat)?
    private var adjustment: Task<Void, Never>?
    var returningID: Data? { anchor?.id }

    /// A new query starts at the top, including after a return to no matches.
    /// Keep the field and its current editor attached while the results change.
    func resetSearch() {
        adjustment?.cancel()
        anchor = nil
        controller.scrollToTop(animated: false)
    }

    func remember(_ key: String) {
        adjustment?.cancel()
        let id = Data(key.utf8)
        anchor = frames[id].flatMap { $0.isEmpty ? nil : (id, $0.minY - controller.verticalOffset) }
        frames.removeAll()
    }

    fileprivate func measure(_ rows: [Data: CGRect]) {
        frames = rows
        guard let anchor, !rows.isEmpty else { return }
        self.anchor = nil
        // The initial offset covers external navigation and removed rows.
        // Adjust once after measurement if the selected row moved.
        guard let row = rows[anchor.id], !row.isEmpty else { return }
        adjustment = Task { @MainActor [weak self] in
            guard !Task.isCancelled, let self, let row = frames[anchor.id], !row.isEmpty else { return }
            controller.scrollTo(y: row.minY - anchor.top, animated: false)
            if let visible = controller.visibleBounds, !visible.intersects(row) {
                controller.reveal(top: row.minY, bottom: row.maxY)
            }
        }
    }
}

extension View {
    package func vaporListRow(_ id: String) -> some View {
        background {
            GeometryReader { geometry in
                Color.clear.preference(key: VaporListRowFrames.self,
                    value: [Data(id.utf8): geometry.frame(in: .named("vaporListDocument"))])
            }
        }
    }

    @MainActor func vaporListDocument(_ position: VaporListPosition?) -> some View {
        coordinateSpace(name: "vaporListDocument")
            .onPreferenceChange(VaporListRowFrames.self) { rows in position?.measure(rows) }
    }
}

#if os(macOS)
/// Keep the first visible turn in place as rows above it change. The row
/// frames are relative to the document, so scrolling publishes no geometry.
@MainActor
package final class VaporReadingPosition {
    package let controller = VaporScrollController()
    private weak var view: NSScrollView?
    private var scope: AnyHashable?
    private var width: CGFloat = 0
    private var frames: [Data: CGRect] = [:]

    package init() {}

    // Two conversations can have identical geometry. Revoke a pending
    // offset even when that replacement publishes no preference change.
    func changeScope(_ next: AnyHashable?) {
        guard next != scope else { return }
        (controller.scrollView as? VaporDocumentLayout)?.readingTarget = nil
        scope = next
        frames.removeAll()
    }

    func measure(_ next: [Data: CGRect], scope: AnyHashable?) {
        guard let scroll = controller.scrollView, let document = scroll as? VaporDocumentLayout else { return }
        let visible = scroll.contentView.bounds
        defer {
            view = scroll
            self.scope = scope
            width = visible.width
            frames = next
        }
        guard let scope, view === scroll, self.scope == scope, width == visible.width, !visible.isEmpty,
              visible.minY > 0, visible.maxY <= (scroll.documentView?.frame.height ?? 0) + 0.5,
              document.pendingReveal == nil else {
            document.readingTarget = nil
            return
        }

        // If several changes land before the next layout, keep the original
        // offset and read the most recent position of that row.
        guard document.readingTarget == nil, let row = anchor(in: visible, after: next),
              let current = next[row.key], abs(current.minY - row.value.minY) >= 0.5 else { return }
        let movement = controller.movement
        let top = row.value.minY - visible.minY
        document.readingTarget = { [weak self, weak scroll] in
            guard let self, let scroll, scroll === controller.scrollView, self.scope == scope,
                  controller.movement == movement, scroll.contentView.bounds == visible,
                  let frame = frames[row.key], !frame.isEmpty,
                  abs(frame.minY - row.value.minY) >= 0.5 else { return nil }
            return frame.minY - top
        }
    }

    /// Prefer a turn that crosses the top edge to its enclosing chapter.
    /// With a gap at the top, follow the first surviving row below the gap.
    private func anchor(in visible: CGRect, after: [Data: CGRect]) -> (key: Data, value: CGRect)? {
        var best: (key: Data, value: CGRect)?
        for (key, row) in frames {
            guard !row.isEmpty, row.intersects(visible), let new = after[key], !new.isEmpty else { continue }
            if let current = best?.value {
                if row.minY == current.minY {
                    guard row.height < current.height else { continue }
                } else if current.minY <= visible.minY {
                    guard row.minY <= visible.minY, row.minY > current.minY else { continue }
                } else if row.minY > current.minY {
                    continue
                }
            }
            best = (key, row)
        }
        return best
    }
}

package extension View {
    @MainActor func vaporReadingDocument<Scope: Hashable & Sendable>(_ position: VaporReadingPosition, scope: Scope?) -> some View {
        coordinateSpace(name: "vaporListDocument")
            .onChange(of: scope) { _, next in position.changeScope(next) }
            .onPreferenceChange(VaporListRowFrames.self) { rows in
                position.measure(rows, scope: scope)
            }
    }
}
#endif

// MARK: - Shared Scroll Height Relay & Document Wrapper

@MainActor
private final class VaporScrollHeightRelay {
    var onChange: ((CGFloat) -> Void)?
    #if os(macOS)
    weak var clip: VaporGPUClipView?
    #endif
}

/// A document can contain its own viewport, such as a multiline editor
/// or a scrolling plugin. Leave wheel targeting to AppKit while it is present.
struct VaporNestedScrollKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

private struct VaporScrollDocument<Content: View>: View {
    let content: Content
    let relay: VaporScrollHeightRelay
    let environment: EnvironmentValues
    var keepsTopVisible = false

    var body: some View {
        #if os(macOS)
        if keepsTopVisible {
            TopAlignedDocument { measuredContent }
        } else {
            measuredContent
        }
        #else
        measuredContent
        #endif
    }

    private var measuredContent: some View {
        content
            .coordinateSpace(name: VaporScrollController.documentSpace)
            #if os(macOS)
            // Report the natural height even while the host has the previous
            // document's frame. An inserted row can then grow past that frame.
            .fixedSize(horizontal: false, vertical: true)
            .environment(\.self, environment)
            .onPreferenceChange(VaporNestedScrollKey.self) { [relay] nested in
                Task { @MainActor in relay.clip?.hasNestedScroll = nested }
            }
            #elseif os(iOS)
            // Copy the window's inputs. Replacing the child controller's
            // environment makes disabled buttons report as enabled.
            .disabled(!environment.isEnabled)
            .accessibilityHidden(environment.vaporViewportConcealed)
            .environment(\.vaporViewportConcealed, environment.vaporViewportConcealed)
            .font(environment.font)
            .foregroundStyle(VaporTheme.ink)
            .tint(VaporTheme.accent)
            .redacted(reason: environment.redactionReasons)
            .environment(\.scenePhase, environment.scenePhase)
            .environment(\.vaporSessionMotionVisible, environment.vaporSessionMotionVisible)
            .environment(environment[VaporOverlayCoordinator.self])
            .environment(environment[WorkflowNavigation.self])
            .environment(\.vaporProjectLabels, environment.vaporProjectLabels)
            .environment(\.vaporReadingStyle, environment.vaporReadingStyle)
            .environment(\.vaporBlobSource, environment.vaporBlobSource)
            .environment(\.vaporSessionSlotProjection, environment.vaporSessionSlotProjection)
            #endif
            // Observe the document itself. Propagating a preference through
            // every row also walks all the controls inside those rows.
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { [relay] height in
                Task { @MainActor in relay.onChange?(height) }
            }
    }
}

/// A gesture extends one deadline. Only the first event schedules the wake-up.
struct VaporScrollFade {
    private var deadline: TimeInterval?

    mutating func show(at time: TimeInterval) -> Bool {
        let start = deadline == nil
        deadline = time + 0.65
        return start
    }

    mutating func remaining(at time: TimeInterval) -> TimeInterval {
        guard let deadline, deadline > time else {
            self.deadline = nil
            return 0
        }
        return deadline - time
    }
}

// MARK: - macOS Layer-Backed NSScrollView + Matte Overlay Scroller

#if os(macOS)
public typealias VaporGPUClipView = VaporViewport.VaporGPUClipView
public typealias VaporOverlayScroller = VaporViewport.VaporOverlayScroller

enum VaporDocumentWork: String, CaseIterable {
    case root, fit, layout
}

/// A display test can observe one scroll view without scheduling any layout.
@MainActor
protocol VaporDocumentObserver: AnyObject {
    func begin(_ work: VaporDocumentWork)
    func end()
}

/// Keep the app palette live when a person changes appearance.
open class VaporOverlayScrollView: VaporViewport.VaporOverlayScrollView {
    weak var documentObserver: (any VaporDocumentObserver)?
    public override var indicatorInk: NSColor { VaporTheme.inkNSColor }
}

/// AppKit can give SwiftUI the previous document height for one frame as rows
/// arrive. Place the content at the top during that pass. The height reader stays
/// inside this layout so the scroll view can measure the full document next.
private struct TopAlignedDocument: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        var size = CGSize.zero
        for child in subviews {
            let fitted = child.sizeThatFits(proposal)
            size.width = max(size.width, fitted.width)
            size.height = max(size.height, fitted.height)
        }
        // A fit asks for the natural height. During layout, occupy the old
        // frame so SwiftUI cannot center a taller or shorter document in it.
        if let height = proposal.height, height < .greatestFiniteMagnitude { size.height = height }
        return size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for child in subviews {
            child.place(at: bounds.origin, anchor: .topLeading, proposal: proposal)
        }
    }
}

@MainActor
private protocol VaporDocumentLayout: AnyObject {
    var pendingReveal: (bottom: CGFloat, origin: CGPoint)? { get set }
    var readingTarget: (() -> CGFloat?)? { get set }
}

/// Keep AppKit's scroll view, clip and document eligible for responsive
/// scrolling. SwiftUI measures and draws the contents of this flipped plane.
/// The system retains the original wheel events, momentum and elastic edges.
private final class VaporScrollPage: NSView {
    override var isFlipped: Bool { true }
}

final class VaporHostingScrollView<Content: View>: VaporOverlayScrollView, VaporDocumentLayout {
    fileprivate weak var motion: VaporScrollController?
    fileprivate var initialOffsetY: CGFloat = 0
    fileprivate var onEmptyClick: (() -> Void)?
    fileprivate var acceptsEmptyClick = true

    override func mouseDown(with event: NSEvent) {
        if acceptsEmptyClick,
           !event.modifierFlags.contains(.control),
           let onEmptyClick,
           let doc = documentView
        {
            let point = contentView.convert(event.locationInWindow, from: nil)
            if contentView.bounds.contains(point), point.y >= doc.frame.maxY {
                onEmptyClick()
                return
            }
        }
        super.mouseDown(with: event)
    }

    override func reflectScrolledClipView(_ clipView: NSClipView) {
        super.reflectScrolledClipView(clipView)
        motion?.moved(in: self, to: clipView.bounds, height: documentView?.frame.height ?? 0)
    }

    private let hostingController: NSHostingController<VaporScrollDocument<Content>>
    private var hostingView: NSView { hostingController.view }
    // Only the document or its proposed width can change the fitted
    // height. Moving the clip bounds and resizing vertically cannot.
    private var measuredWidth: CGFloat?
    private(set) var documentMeasurements = 0
    private var revealScheduled = false
    fileprivate var pendingReveal: (bottom: CGFloat, origin: CGPoint)? {
        didSet { if pendingReveal != nil { invalidateDocumentSize() } }
    }
    // The total height can stay the same when a section grows above the
    // reader and another shrinks below. Schedule layout in either case.
    fileprivate var readingTarget: (() -> CGFloat?)? {
        didSet { if readingTarget != nil { invalidateDocumentSize() } }
    }
    private var lastScrollResetToken: Int = 0
    private let heightRelay = VaporScrollHeightRelay()

    init(rootView: Content, environment: EnvironmentValues, keepsTopVisible: Bool) {
        self.hostingController = NSHostingController(
            rootView: VaporScrollDocument(content: rootView, relay: heightRelay, environment: environment,
                                          keepsTopVisible: keepsTopVisible)
        )
        super.init(frame: .zero)
        // This view owns its document frame. Avoid intrinsic, minimum,
        // and maximum size probes for an unconstrained hosting view.
        hostingController.sizingOptions = []
        heightRelay.clip = contentView as? VaporGPUClipView
        heightRelay.onChange = { [weak self] height in
            guard let self, self.measuredWidth != nil,
                  max(ceil(height), 1) != self.hostingView.frame.height else { return }
            self.invalidateDocumentSize()
        }

        hostingView.wantsLayer = true
        hostingView.layerContentsRedrawPolicy = .onSetNeedsDisplay
        hostingView.translatesAutoresizingMaskIntoConstraints = true
        let page = VaporScrollPage(frame: .zero)
        page.wantsLayer = true
        page.layerContentsRedrawPolicy = .onSetNeedsDisplay
        page.addSubview(hostingView)
        documentView = page
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(rootView: Content, scrollToTopTrigger: Int, environment: EnvironmentValues, keepsTopVisible: Bool) {
        let observer = documentObserver
        observer?.begin(.root)
        hostingController.rootView = VaporScrollDocument(content: rootView, relay: heightRelay, environment: environment,
                                                        keepsTopVisible: keepsTopVisible)
        observer?.end()
        // The height relay invalidates the fit when rows grow or shrink.
        // A live status change can redraw in place at the same width.

        if scrollToTopTrigger != lastScrollResetToken {
            lastScrollResetToken = scrollToTopTrigger
            pendingReveal = nil
            readingTarget = nil
            contentView.scroll(to: .zero)
            reflectScrolledClipView(contentView)
        }
    }

    override func layout() {
        super.layout()
        syncDocumentFrame()
        if initialOffsetY > 0, measuredWidth != nil, contentView.bounds.height > 0 {
            let end = max(0, hostingView.frame.height - contentView.bounds.height)
            // A saved selection can arrive before the first measurement.
            // Keep its reveal and the page's landing point in one movement.
            let reveal = pendingReveal.map { $0.bottom - contentView.bounds.height } ?? 0
            let target = min(max(initialOffsetY, contentView.bounds.minY, reveal), end)
            initialOffsetY = 0
            pendingReveal = nil
            motion?.revealing = true
            defer { motion?.revealing = false }
            contentView.scroll(to: NSPoint(x: 0, y: target))
            reflectScrolledClipView(contentView)
        }
        guard pendingReveal != nil, measuredWidth != nil, !revealScheduled else { return }
        // AppKit can size the document and then resize the clip in separate
        // layout passes in this turn. Apply only the most recent request.
        revealScheduled = true
        Task { @MainActor [weak self] in self?.finishReveal() }
    }

    private func finishReveal() {
        revealScheduled = false
        guard let pendingReveal, measuredWidth != nil else { return }
        self.pendingReveal = nil
        // The viewport can resize between the selection and this layout.
        let visible = contentView.bounds
        guard visible.origin == pendingReveal.origin, pendingReveal.bottom > visible.maxY else { return }
        let end = max(0, hostingView.frame.height - visible.height)
        motion?.revealing = true
        defer { motion?.revealing = false }
        contentView.scroll(to: NSPoint(x: 0, y: min(pendingReveal.bottom - visible.height, end)))
        reflectScrolledClipView(contentView)
    }

    private func invalidateDocumentSize() {
        measuredWidth = nil
        needsLayout = true
    }

    private func syncDocumentFrame() {
        let viewportWidth = contentView.bounds.width
        guard viewportWidth > 0, viewportWidth.isFinite, measuredWidth != viewportWidth else { return }
        measuredWidth = viewportWidth
        documentMeasurements += 1

        let observer = documentObserver
        observer?.begin(.fit)
        let fitted = hostingController.sizeThatFits(
            in: NSSize(width: viewportWidth, height: .greatestFiniteMagnitude)
        )
        observer?.end()
        observer?.begin(.layout)
        defer { observer?.end() }
        let targetHeight = max(ceil(fitted.height), 1)
        let newSize = NSSize(width: viewportWidth, height: targetHeight)

        // Resolve the target before AppKit clamps a shrinking page to the
        // new bottom. Place the page and clip together in this layout pass.
        let target = readingTarget?()
        readingTarget = nil
        let wasRevealing = motion?.revealing ?? false
        if target != nil { motion?.revealing = true }
        defer { if target != nil { motion?.revealing = wasRevealing } }

        if abs(hostingView.frame.origin.x) > 0.5
            || abs(hostingView.frame.origin.y) > 0.5
            || abs(hostingView.frame.width - newSize.width) > 0.5
            || abs(hostingView.frame.height - newSize.height) > 0.5
        {
            let frame = NSRect(origin: .zero, size: newSize)
            documentView?.frame = frame
            hostingView.frame = frame
        }
        if let target {
            let end = max(0, targetHeight - contentView.bounds.height)
            contentView.scroll(to: NSPoint(x: 0, y: min(max(0, target), end)))
            reflectScrolledClipView(contentView)
        }
        hostingView.layoutSubtreeIfNeeded()
    }
}
#endif

// MARK: - iPhone scroll view

#if os(iOS)
@MainActor
private final class EmptyTapDelegate: NSObject, UIGestureRecognizerDelegate {
    var shouldReceive: (@MainActor (UITouch) -> Bool)?

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        shouldReceive?(touch) ?? false
    }
}

private final class VaporIOSHostingScrollView<Content: View>: UIScrollView, UIScrollViewDelegate {
    fileprivate weak var motion: VaporScrollController?
    fileprivate var initialOffsetY: CGFloat = 0
    private let emptyTapDelegate = EmptyTapDelegate()
    private var emptyTap: UITapGestureRecognizer?
    fileprivate var onEmptyClick: (() -> Void)? {
        didSet { updateEmptyTap() }
    }
    fileprivate var acceptsEmptyClick = true {
        didSet { updateEmptyTap() }
    }

    private func updateEmptyTap() {
        let active = acceptsEmptyClick && onEmptyClick != nil
        if active, emptyTap == nil {
            let tap = UITapGestureRecognizer(target: self, action: #selector(handleEmptyTap))
            tap.cancelsTouchesInView = false
            tap.delegate = emptyTapDelegate
            emptyTapDelegate.shouldReceive = { [weak self] touch in
                guard let self, self.acceptsEmptyClick, self.onEmptyClick != nil else { return false }
                let point = touch.location(in: self)
                return self.bounds.contains(point) && point.y >= self.hostingView.frame.maxY
            }
            addGestureRecognizer(tap)
            emptyTap = tap
        }
        emptyTap?.isEnabled = active
    }
    private let hostingController: UIHostingController<VaporScrollDocument<Content>>
    private var hostingView: UIView { hostingController.view }
    private var lastScrollResetToken: Int = 0
    private let heightRelay = VaporScrollHeightRelay()
    private let indicatorThumbLayer = CALayer()
    private var fade = VaporScrollFade()
    private var fadeTask: Task<Void, Never>?
    private var measuredWidth: CGFloat?
    private var refreshAction: RefreshAction?

    init(rootView: Content, environment: EnvironmentValues) {
        self.hostingController = UIHostingController(
            rootView: VaporScrollDocument(content: rootView, relay: heightRelay, environment: environment)
        )
        super.init(frame: .zero)

        delegate = self
        backgroundColor = .clear
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        alwaysBounceVertical = true
        alwaysBounceHorizontal = false
        isDirectionalLockEnabled = true
        keyboardDismissMode = .interactive
        contentInsetAdjustmentBehavior = .never

        hostingView.backgroundColor = .clear
        hostingView.translatesAutoresizingMaskIntoConstraints = true
        addSubview(hostingView)
        concealDocument(environment.vaporViewportConcealed)

        indicatorThumbLayer.cornerRadius = 2
        indicatorThumbLayer.cornerCurve = .continuous
        indicatorThumbLayer.opacity = 0
        indicatorThumbLayer.zPosition = 999
        layer.addSublayer(indicatorThumbLayer)

        heightRelay.onChange = { [weak self] height in
            guard let self, self.measuredWidth != nil, max(ceil(height), 1) != self.hostingView.frame.height else { return }
            self.measuredWidth = nil
            self.setNeedsLayout()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func concealDocument(_ covered: Bool) {
        // The hosting view has its own accessibility container, separate
        // from the scroll view. Keep it attached so local edits survive.
        accessibilityElementsHidden = covered
        hostingView.accessibilityElementsHidden = covered
        hostingView.isHidden = covered
    }

    func update(rootView: Content, scrollToTopTrigger: Int, environment: EnvironmentValues) {
        hostingController.rootView = VaporScrollDocument(content: rootView, relay: heightRelay, environment: environment)
        concealDocument(environment.vaporViewportConcealed)
        let contrast = environment.colorSchemeContrast == .increased
        let ink = UIColor(VaporTheme.ink).withAlphaComponent(contrast ? 0.8 : 0.42)
        indicatorThumbLayer.backgroundColor = ink.resolvedColor(with: traitCollection).cgColor
        refreshAction = environment.refresh
        if refreshAction != nil && refreshControl == nil {
            let control = UIRefreshControl()
            control.addAction(UIAction { [weak self] _ in
                Task { @MainActor in
                    await self?.refreshAction?()
                    self?.refreshControl?.endRefreshing()
                }
            }, for: .valueChanged)
            refreshControl = control
        } else if refreshAction == nil { refreshControl = nil }
        measuredWidth = nil
        setNeedsLayout()

        if scrollToTopTrigger != lastScrollResetToken {
            lastScrollResetToken = scrollToTopTrigger
            motion?.cancelRowReveal(in: self)
            setContentOffset(.zero, animated: false)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        syncDocumentFrame()
        if initialOffsetY > 0, measuredWidth != nil, bounds.height > 0 {
            let target = min(max(initialOffsetY, contentOffset.y), max(0, contentSize.height - bounds.height))
            initialOffsetY = 0
            motion?.revealing = true
            defer { motion?.revealing = false }
            setContentOffset(CGPoint(x: 0, y: target), animated: false)
        }
        // Restore a saved position first. Only move further if the selected
        // row is outside that viewport once the document has been fitted.
        if let motion, motion.scrollView === self, measuredWidth != nil,
           let target = motion.rowReveal.take(in: bounds, documentHeight: contentSize.height, attached: window != nil) {
            motion.revealing = true
            defer { motion.revealing = false }
            setContentOffset(CGPoint(x: 0, y: target), animated: false)
        }
        updateIndicatorGeometry()
    }

    private func syncDocumentFrame() {
        let viewportWidth = bounds.width
        guard viewportWidth > 0, measuredWidth != viewportWidth else { return }
        measuredWidth = viewportWidth

        let fitted = hostingController.sizeThatFits(
            in: CGSize(width: viewportWidth, height: .greatestFiniteMagnitude)
        )
        let targetHeight = max(ceil(fitted.height), 1)
        let newSize = CGSize(width: viewportWidth, height: targetHeight)
        if abs(hostingView.frame.origin.x) > 0.5
            || abs(hostingView.frame.origin.y) > 0.5
            || abs(hostingView.frame.width - newSize.width) > 0.5
            || abs(hostingView.frame.height - newSize.height) > 0.5
        {
            hostingView.frame = CGRect(origin: .zero, size: newSize)
        }
        if abs(contentSize.width - newSize.width) > 0.5 || abs(contentSize.height - newSize.height) > 0.5 {
            contentSize = newSize
        }
    }

    @discardableResult
    private func updateIndicatorGeometry() -> Bool {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard let frame = VaporScrollThumb.frame(in: bounds, document: contentSize.height) else {
            indicatorThumbLayer.opacity = 0
            return false
        }
        if frame != indicatorThumbLayer.frame { indicatorThumbLayer.frame = frame }
        return true
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        // Even a bounce on a short page is a reading gesture.
        motion?.cancelRowReveal(in: self)
        motion?.stopSweep()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        motion?.moved(in: self, to: bounds, height: contentSize.height)
        guard window != nil, updateIndicatorGeometry() else { return }
        if indicatorThumbLayer.opacity < 1 { showIndicator(true) }
        guard fade.show(at: CACurrentMediaTime()) else { return }
        fadeTask = Task { @MainActor [weak self] in
            while let remaining = self?.fade.remaining(at: CACurrentMediaTime()), remaining > 0 {
                do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
            }
            self?.showIndicator(false)
            self?.fadeTask = nil
        }
    }

    private func showIndicator(_ visible: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(UIAccessibility.isReduceMotionEnabled || window == nil)
        CATransaction.setAnimationDuration(visible ? 0.08 : 0.24)
        indicatorThumbLayer.opacity = visible ? 1 : 0
        CATransaction.commit()
    }

    @objc private func handleEmptyTap() {
        guard acceptsEmptyClick else { return }
        onEmptyClick?()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            if let motion, motion.scrollView === self, !motion.rowReveal.frame.isEmpty { setNeedsLayout() }
            return
        }
        motion?.cancelRowReveal(in: self)
        fadeTask?.cancel()
        fadeTask = nil
        fade = VaporScrollFade()
        showIndicator(false)
    }
}
#endif

// MARK: - Cross-Platform `VaporScrollController` & `VaporSmoothScrollView`

/// Programmatic scroll controller shared by macOS (`NSScrollView`) and iOS (`UIScrollView`).
@MainActor
public final class VaporScrollController {
    static let documentSpace = "vaporScrollDocument"
    weak var sweep: ActivitySweep.Playback?

    fileprivate func stopSweep() {
        sweep?.pass = nil
        sweep = nil
    }

    func allowsSweep(in frame: CGRect) -> Bool {
        guard let scrollView, let window = scrollView.window, visibleBounds?.intersects(frame) == true else { return false }
        #if os(macOS)
        return window.occlusionState.contains(.visible) && !scrollView.inLiveResize
        #elseif os(iOS)
        return window.windowScene?.activationState == .foregroundActive
            && !scrollView.isTracking && !scrollView.isDragging && !scrollView.isDecelerating
        #endif
    }

    /// A restricted reader replaces its one authorized window as the person
    /// scrolls. Revealing a selected row must not request another window.
    var onScroll: ((CGRect, CGFloat, Bool) -> Void)?
    fileprivate var revealing = false
    private var lastY: CGFloat = 0

    fileprivate func moved(in view: AnyObject, to bounds: CGRect, height: CGFloat) {
        guard view === scrollView, bounds.height > 0, height > 0 else { return }
        let y = min(max(0, bounds.minY), max(0, height - bounds.height))
        let previous = lastY
        lastY = y
        guard y != previous else { return }
        stopSweep()
        guard !revealing else { return }
        #if os(macOS)
        movement &+= 1
        onMovement?()
        #endif
        onScroll?(bounds, height, y > previous)
    }

    #if os(macOS)
    package private(set) weak var scrollView: NSScrollView?

    /// A pending page can check whether the viewport moved without
    /// publishing offsets or scheduling a timer for every wheel event.
    package private(set) var movement: UInt64 = 0
    /// Includes wheels without a trackpad gesture. Keep this independent
    /// of the document's paging callback and never publish raw offsets.
    package var onMovement: (() -> Void)?
    var verticalOffset: CGFloat { lastY }
    private let wheelTargetsViewport: Bool

    /// Use only for documents whose controls all scroll with the page.
    public init(wheelTargetsViewport: Bool) {
        self.wheelTargetsViewport = wheelTargetsViewport
    }

    var didAttach: ((NSScrollView) -> Void)?

    func attach(_ view: NSScrollView, wheelTargetsViewport: Bool = false) {
        (view.contentView as? VaporGPUClipView)?.wheelTargetsViewport = wheelTargetsViewport || self.wheelTargetsViewport
        guard view !== scrollView else { return }
        lastY = view.contentView.bounds.minY
        scrollView = view
        didAttach?(view)
    }
    #elseif os(iOS)
    /// The visible offset survives detaching the hosted document. Read it when
    /// recreating the viewport instead of publishing every scroll to SwiftUI.
    public var verticalOffset: CGFloat { lastY }

    fileprivate var rowReveal = VaporRowReveal()

    /// Keep the latest measurement until the attached viewport can reveal the selection.
    public func measureSelectedRow(_ frame: CGRect, requested: Bool) {
        rowReveal.measure(frame, requested: requested)
        if !rowReveal.frame.isEmpty { scrollView?.setNeedsLayout() }
    }

    public func cancelRowReveal() {
        rowReveal.frame = .zero
    }

    fileprivate func cancelRowReveal(in view: UIScrollView) {
        if view === scrollView { rowReveal.frame = .zero }
    }

    fileprivate weak var scrollView: UIScrollView? {
        didSet {
            if scrollView !== oldValue {
                if oldValue != nil { rowReveal.frame = .zero }
                lastY = scrollView?.contentOffset.y ?? 0
            }
        }
    }
    #endif

    public init() {
        #if os(macOS)
        wheelTargetsViewport = false
        #endif
    }

    var visibleBounds: CGRect? {
        #if os(macOS)
        scrollView?.contentView.bounds
        #elseif os(iOS)
        scrollView?.bounds
        #endif
    }

    public func scrollToTop(animated: Bool = true) {
        scrollTo(y: 0, animated: animated)
    }

    public func reveal(top: CGFloat, bottom: CGFloat) {
        #if os(macOS)
        guard let scrollView else { return }
        let document = scrollView as? VaporDocumentLayout
        document?.pendingReveal = nil
        document?.readingTarget = nil
        let visible = scrollView.contentView.bounds
        if top < visible.minY {
            scrollTo(y: top, animated: false)
        } else if bottom > visible.maxY {
            // A new row can request keyboard focus before the document's height
            // preference arrives. Fit before clamping to the new bottom.
            if bottom > (scrollView.documentView?.bounds.height ?? 0), let document {
                document.pendingReveal = (bottom, visible.origin)
            } else {
                scrollTo(y: bottom - visible.height, animated: false)
            }
        }
        #elseif os(iOS)
        guard let scrollView else { return }
        let visibleMinY = scrollView.contentOffset.y
        let visibleMaxY = visibleMinY + scrollView.bounds.height
        if top < visibleMinY {
            scrollTo(y: top, animated: false)
        } else if bottom > visibleMaxY {
            scrollTo(y: bottom - scrollView.bounds.height, animated: false)
        }
        #endif
    }

    public func scrollTo(y: CGFloat, animated: Bool = true) {
        revealing = true
        defer { revealing = false }
        #if os(macOS)
        guard let scrollView else { return }
        let document = scrollView as? VaporDocumentLayout
        document?.pendingReveal = nil
        document?.readingTarget = nil
        // Drain pending changes before using the height, without forcing
        // a new measurement on every arrow key or selection.
        scrollView.layoutSubtreeIfNeeded()
        let clipView = scrollView.contentView
        let docHeight = scrollView.documentView?.bounds.height ?? 0
        let maxY = max(0, docHeight - clipView.bounds.height)
        let clampedY = min(max(0, y), maxY)
        let target = NSPoint(x: 0, y: clampedY)

        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                clipView.animator().setBoundsOrigin(target)
            }, completionHandler: { [weak scrollView] in
                Task { @MainActor in
                    guard let scrollView else { return }
                    scrollView.reflectScrolledClipView(scrollView.contentView)
                }
            })
        } else {
            clipView.scroll(to: target)
            scrollView.reflectScrolledClipView(clipView)
        }
        #elseif os(iOS)
        guard let scrollView else { return }
        rowReveal.frame = .zero
        scrollView.layoutIfNeeded()
        let maxY = max(0, scrollView.contentSize.height - scrollView.bounds.height)
        let clampedY = min(max(0, y), maxY)
        scrollView.setContentOffset(CGPoint(x: 0, y: clampedY), animated: animated && !UIAccessibility.isReduceMotionEnabled)
        #endif
    }
}

#if os(macOS)
public struct VaporSmoothScrollView<Content: View>: NSViewRepresentable {
    public var scrollToTopTrigger: Int
    public var controller: VaporScrollController?
    private let initialOffsetY: CGFloat
    private let keepsTopVisible: Bool
    private let wheelTargetsViewport: Bool
    private let onEmptyClick: (() -> Void)?
    @ViewBuilder public let content: () -> Content

    public init(
        scrollToTopTrigger: Int = 0,
        controller: VaporScrollController? = nil,
        keepsTopVisible: Bool = true,
        initialOffsetY: CGFloat = 0,
        wheelTargetsViewport: Bool = false,
        onEmptyClick: (() -> Void)? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.scrollToTopTrigger = scrollToTopTrigger
        self.controller = controller
        self.keepsTopVisible = keepsTopVisible
        self.initialOffsetY = initialOffsetY
        self.wheelTargetsViewport = wheelTargetsViewport
        self.onEmptyClick = onEmptyClick
        self.content = content
    }

    /// A reader with no inner scrollers can skip SwiftUI hit testing for
    /// the whole gesture. Clicks and text selection use the usual targets.
    private func attach(_ view: NSScrollView) {
        if let controller {
            controller.attach(view, wheelTargetsViewport: wheelTargetsViewport)
        } else {
            (view.contentView as? VaporGPUClipView)?.wheelTargetsViewport = wheelTargetsViewport
        }
    }

    public func makeNSView(context: Context) -> NSScrollView {
        let root = content()
        let scrollView = VaporHostingScrollView(rootView: root, environment: context.environment, keepsTopVisible: keepsTopVisible)
        scrollView.initialOffsetY = initialOffsetY
        scrollView.motion = controller
        scrollView.acceptsEmptyClick = context.environment.isEnabled
        scrollView.onEmptyClick = onEmptyClick
        attach(scrollView)
        return scrollView
    }

    // The viewport fills the offered space. Only the document needs a height
    // measurement. Let AppKit handle an unspecified or unbounded proposal.
    public func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height,
              width.isFinite, height.isFinite, width >= 0, height >= 0 else { return nil }
        return CGSize(width: width, height: height)
    }

    public func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard let scrollView = nsView as? VaporHostingScrollView<Content> else { return }
        scrollView.motion = controller
        scrollView.acceptsEmptyClick = context.environment.isEnabled
        scrollView.onEmptyClick = onEmptyClick
        attach(scrollView)
        scrollView.update(rootView: content(), scrollToTopTrigger: scrollToTopTrigger,
                          environment: context.environment, keepsTopVisible: keepsTopVisible)
    }
}
#elseif os(iOS)
public struct VaporSmoothScrollView<Content: View>: UIViewRepresentable {
    public var scrollToTopTrigger: Int
    public var controller: VaporScrollController?
    private let initialOffsetY: CGFloat
    private let onEmptyClick: (() -> Void)?
    @ViewBuilder public let content: () -> Content

    public init(
        scrollToTopTrigger: Int = 0,
        controller: VaporScrollController? = nil,
        initialOffsetY: CGFloat = 0,
        wheelTargetsViewport: Bool = false,
        onEmptyClick: (() -> Void)? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.scrollToTopTrigger = scrollToTopTrigger
        self.controller = controller
        self.initialOffsetY = initialOffsetY
        self.onEmptyClick = onEmptyClick
        self.content = content
    }

    public func makeUIView(context: Context) -> UIScrollView {
        let root = content()
        let scrollView = VaporIOSHostingScrollView(rootView: root, environment: context.environment)
        scrollView.initialOffsetY = initialOffsetY
        scrollView.motion = controller
        scrollView.acceptsEmptyClick = context.environment.isEnabled
        scrollView.onEmptyClick = onEmptyClick
        controller?.scrollView = scrollView
        return scrollView
    }

    public func updateUIView(_ uiView: UIScrollView, context: Context) {
        guard let scrollView = uiView as? VaporIOSHostingScrollView<Content> else { return }
        scrollView.motion = controller
        scrollView.acceptsEmptyClick = context.environment.isEnabled
        scrollView.onEmptyClick = onEmptyClick
        controller?.scrollView = scrollView
        scrollView.update(rootView: content(), scrollToTopTrigger: scrollToTopTrigger, environment: context.environment)
    }
}
#endif
