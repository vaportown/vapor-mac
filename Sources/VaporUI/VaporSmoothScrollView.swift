// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif
import QuartzCore
import SwiftUI

/// Align the header, document, and footer. Apply the margin inside a
/// scroller so its indicator and drag target stay against the window edge.
public enum VaporPageMargin: CGFloat {
    case compact = 12
    case regular = 16
}

public extension View {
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

private struct VaporScrollHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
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
            .font(environment.font)
            .foregroundStyle(VaporTheme.ink)
            .tint(VaporTheme.accent)
            .redacted(reason: environment.redactionReasons)
            .environment(\.scenePhase, environment.scenePhase)
            .environment(environment[VaporOverlayCoordinator.self])
            .environment(environment[WorkflowNavigation.self])
            .environment(\.vaporProjectLabels, environment.vaporProjectLabels)
            .environment(\.vaporBlobSource, environment.vaporBlobSource)
            .environment(\.vaporSessionSlotProjection, environment.vaporSessionSlotProjection)
            #endif
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(key: VaporScrollHeightKey.self, value: proxy.size.height)
                }
            )
            .onPreferenceChange(VaporScrollHeightKey.self) { [relay] height in
                Task { @MainActor in relay.onChange?(height) }
            }
    }
}

/// Paint at the viewport edge, independently of AppKit's wider hit target.
enum VaporScrollThumb {
    static func frame(in bounds: CGRect, knob: CGRect) -> CGRect? {
        guard bounds.width >= 4, knob.height > 4, !knob.isEmpty else { return nil }
        let rail = CGRect(x: bounds.maxX - 4, y: knob.minY + 2, width: 4, height: knob.height - 4)
        let clipped = rail.intersection(bounds)
        return clipped.isEmpty ? nil : clipped
    }

    static func frame(in bounds: CGRect, document: CGFloat) -> CGRect? {
        let height = bounds.height
        guard bounds.width >= 4, height > 8, document.isFinite, document > height + 2 else { return nil }
        let track = height - 8
        let thumb = min(track, max(20, height / document * track))
        let progress = min(1, max(0, bounds.minY / (document - height)))
        return CGRect(x: bounds.maxX - 4, y: bounds.minY + 4 + progress * (track - thumb), width: 4, height: thumb)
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
/// Flipped `NSClipView` with GPU-backed layer compositing (`layerContentsRedrawPolicy = .onSetNeedsDisplay`)
/// so the compositor can reuse existing layers while scrolling on ProMotion displays.
public final class VaporGPUClipView: NSClipView {
    override public var isFlipped: Bool { true }
    fileprivate var wheelTargetsViewport = false
    fileprivate var hasNestedScroll = false

    // spec[impl session.grid.scale]
    // A document with no nested scroll areas has one wheel target. Leave the
    // gesture, momentum, and elastic edges to the enclosing NSScrollView.
    public override func hitTest(_ point: NSPoint) -> NSView? {
        if wheelTargetsViewport, !hasNestedScroll, window?.currentEvent?.type == .scrollWheel,
           frame.contains(point), !isHiddenOrHasHiddenAncestor {
            return self
        }
        return super.hitTest(point)
    }

    override public init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        drawsBackground = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

/// The system retains the drag target and autohide behavior.
public final class VaporOverlayScroller: NSScroller {
    override public class var isCompatibleWithOverlayScrollers: Bool { true }

    override public init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // AppKit clips the paint and drag target to the native knob. Align
    // both by moving the local origin, keeping the frame inside the pane.
    override public func layout() {
        super.layout()
        let knob = rect(for: .knob)
        guard !knob.isEmpty else { return }
        let x = knob.maxX - bounds.width
        if bounds.minX != x { bounds.origin.x = x }
    }

    override public func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {}

    override public func drawKnob() {
        guard let thumb = VaporScrollThumb.frame(in: bounds, knob: rect(for: .knob)) else { return }
        let path = NSBezierPath(roundedRect: thumb, xRadius: 2, yRadius: 2)
        let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        VaporTheme.inkNSColor.withAlphaComponent(contrast ? 0.8 : 0.42).setFill()
        path.fill()
    }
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

/// One viewport for hosted documents, editors, and selectable native text.
/// AppKit can change the system scroller preference while a window is open.
open class VaporOverlayScrollView: NSScrollView {
    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        contentView = VaporGPUClipView(frame: .zero)
        automaticallyAdjustsContentInsets = false
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        drawsBackground = false
        borderType = .noBorder
        hasVerticalScroller = true
        hasHorizontalScroller = false
        autohidesScrollers = true
        scrollerStyle = .overlay
        verticalScroller = VaporOverlayScroller()
        verticalScrollElasticity = .automatic
        horizontalScrollElasticity = .none
        usesPredominantAxisScrolling = true
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public final override var scrollerStyle: NSScroller.Style {
        get { .overlay }
        set { super.scrollerStyle = .overlay }
    }
}

@MainActor
private protocol VaporDocumentLayout: AnyObject {
    var pendingReveal: (bottom: CGFloat, origin: CGPoint)? { get set }
}

final class VaporHostingScrollView<Content: View>: VaporOverlayScrollView, VaporDocumentLayout {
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
        hostingView.autoresizingMask = [.width]

        documentView = hostingView
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(rootView: Content, scrollToTopTrigger: Int, environment: EnvironmentValues, keepsTopVisible: Bool) {
        hostingController.rootView = VaporScrollDocument(content: rootView, relay: heightRelay, environment: environment,
                                                        keepsTopVisible: keepsTopVisible)
        // The height relay invalidates the fit when rows grow or shrink.
        // A live status change can redraw in place at the same width.

        if scrollToTopTrigger != lastScrollResetToken {
            lastScrollResetToken = scrollToTopTrigger
            pendingReveal = nil
            contentView.scroll(to: .zero)
            reflectScrolledClipView(contentView)
        }
    }

    override func layout() {
        super.layout()
        syncDocumentFrame()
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

        let fitted = hostingController.sizeThatFits(
            in: NSSize(width: viewportWidth, height: .greatestFiniteMagnitude)
        )
        let targetHeight = max(ceil(fitted.height), 1)
        let newSize = NSSize(width: viewportWidth, height: targetHeight)
        if abs(hostingView.frame.origin.x) > 0.5
            || abs(hostingView.frame.origin.y) > 0.5
            || abs(hostingView.frame.width - newSize.width) > 0.5
            || abs(hostingView.frame.height - newSize.height) > 0.5
        {
            hostingView.frame = NSRect(origin: .zero, size: newSize)
        }
        hostingView.layoutSubtreeIfNeeded()
    }
}
#endif

// MARK: - iPhone scroll view

#if os(iOS)
private final class VaporIOSHostingScrollView<Content: View>: UIScrollView, UIScrollViewDelegate {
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

    func update(rootView: Content, scrollToTopTrigger: Int, environment: EnvironmentValues) {
        hostingController.rootView = VaporScrollDocument(content: rootView, relay: heightRelay, environment: environment)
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
            setContentOffset(.zero, animated: false)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        syncDocumentFrame()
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

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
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

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window == nil else { return }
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
    #if os(macOS)
    package private(set) weak var scrollView: NSScrollView?
    private let wheelTargetsViewport: Bool

    /// Use only for documents whose controls all scroll with the page.
    public init(wheelTargetsViewport: Bool) {
        self.wheelTargetsViewport = wheelTargetsViewport
    }

    var didAttach: ((NSScrollView) -> Void)?

    func attach(_ view: NSScrollView, wheelTargetsViewport: Bool = false) {
        (view.contentView as? VaporGPUClipView)?.wheelTargetsViewport = wheelTargetsViewport || self.wheelTargetsViewport
        guard view !== scrollView else { return }
        scrollView = view
        didAttach?(view)
    }
    #elseif os(iOS)
    fileprivate weak var scrollView: UIScrollView?
    #endif

    public init() {
        #if os(macOS)
        wheelTargetsViewport = false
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
        #if os(macOS)
        guard let scrollView else { return }
        (scrollView as? VaporDocumentLayout)?.pendingReveal = nil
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
    private let keepsTopVisible: Bool
    private let wheelTargetsViewport: Bool
    @ViewBuilder public let content: () -> Content

    public init(
        scrollToTopTrigger: Int = 0,
        controller: VaporScrollController? = nil,
        keepsTopVisible: Bool = true,
        wheelTargetsViewport: Bool = false,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.scrollToTopTrigger = scrollToTopTrigger
        self.controller = controller
        self.keepsTopVisible = keepsTopVisible
        self.wheelTargetsViewport = wheelTargetsViewport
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
        attach(scrollView)
        scrollView.update(rootView: content(), scrollToTopTrigger: scrollToTopTrigger,
                          environment: context.environment, keepsTopVisible: keepsTopVisible)
    }
}
#elseif os(iOS)
public struct VaporSmoothScrollView<Content: View>: UIViewRepresentable {
    public var scrollToTopTrigger: Int
    public var controller: VaporScrollController?
    @ViewBuilder public let content: () -> Content

    public init(
        scrollToTopTrigger: Int = 0,
        controller: VaporScrollController? = nil,
        wheelTargetsViewport: Bool = false,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.scrollToTopTrigger = scrollToTopTrigger
        self.controller = controller
        self.content = content
    }

    public func makeUIView(context: Context) -> UIScrollView {
        let root = content()
        let scrollView = VaporIOSHostingScrollView(rootView: root, environment: context.environment)
        controller?.scrollView = scrollView
        return scrollView
    }

    public func updateUIView(_ uiView: UIScrollView, context: Context) {
        guard let scrollView = uiView as? VaporIOSHostingScrollView<Content> else { return }
        controller?.scrollView = scrollView
        scrollView.update(rootView: content(), scrollToTopTrigger: scrollToTopTrigger, environment: context.environment)
    }
}
#endif
