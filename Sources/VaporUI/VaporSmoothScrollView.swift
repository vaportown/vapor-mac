// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif
import QuartzCore
import SwiftUI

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
    var onChange: (() -> Void)?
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

    #if os(iOS)
    // The child UIHostingController owns the accessibility state of its document.
    @Environment(\.accessibilityEnabled) private var documentAccessibilityEnabled
    #endif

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
            #if os(iOS)
            .environment(\.accessibilityEnabled, documentAccessibilityEnabled)
            #endif
            .environment(\.self, environment)
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(key: VaporScrollHeightKey.self, value: proxy.size.height)
                }
            )
            .onPreferenceChange(VaporScrollHeightKey.self) { [relay] _ in
                Task { @MainActor in relay.onChange?() }
            }
    }
}

// MARK: - macOS Layer-Backed NSScrollView + Matte Overlay Scroller

#if os(macOS)
/// Flipped `NSClipView` with GPU-backed layer compositing (`layerContentsRedrawPolicy = .onSetNeedsDisplay`)
/// so the compositor can reuse existing layers while scrolling on ProMotion displays.
public final class VaporGPUClipView: NSClipView {
    override public var isFlipped: Bool { true }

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

/// Ultra-minimal matte overlay scrollbar matching Zed/Rex aesthetics (zero Aqua chrome).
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

    override public func draw(_ dirtyRect: NSRect) {
        drawKnob()
    }

    override public func drawKnob() {
        let knobRect = rect(for: .knob)
        guard !knobRect.isEmpty, knobRect.height > 4 else { return }

        let insetRect = NSRect(
            x: knobRect.maxX - 6,
            y: knobRect.minY + 2,
            width: 4,
            height: max(knobRect.height - 4, 16)
        )
        let path = NSBezierPath(roundedRect: insetRect, xRadius: 2, yRadius: 2)
        VaporTheme.inkNSColor.withAlphaComponent(0.24).setFill()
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
        if let height = proposal.height { size.height = min(size.height, height) }
        return size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for child in subviews {
            child.place(at: bounds.origin, anchor: .topLeading, proposal: proposal)
        }
    }
}

private final class VaporHostingScrollView<Content: View>: NSScrollView {
    private let hostingController: NSHostingController<VaporScrollDocument<Content>>
    private var hostingView: NSView { hostingController.view }
    private var lastScrollResetToken: Int = 0
    private let heightRelay = VaporScrollHeightRelay()

    init(rootView: Content, environment: EnvironmentValues, keepsTopVisible: Bool) {
        self.hostingController = NSHostingController(
            rootView: VaporScrollDocument(content: rootView, relay: heightRelay, environment: environment,
                                          keepsTopVisible: keepsTopVisible)
        )
        super.init(frame: .zero)
        heightRelay.onChange = { [weak self] in
            self?.needsLayout = true
        }

        let clipView = VaporGPUClipView(frame: .zero)
        self.contentView = clipView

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

    override var scrollerStyle: NSScroller.Style {
        get { .overlay }
        set { super.scrollerStyle = .overlay }
    }

    func update(rootView: Content, scrollToTopTrigger: Int, environment: EnvironmentValues, keepsTopVisible: Bool) {
        hostingController.rootView = VaporScrollDocument(content: rootView, relay: heightRelay, environment: environment,
                                                        keepsTopVisible: keepsTopVisible)
        // Measured in the layout pass, as on iOS, and never here: this runs inside the
        // outer SwiftUI update, and a document measured from inside it did not present
        // the rows that update added (a search cleared left them blank).
        needsLayout = true

        if scrollToTopTrigger != lastScrollResetToken {
            lastScrollResetToken = scrollToTopTrigger
            contentView.scroll(to: .zero)
            reflectScrolledClipView(contentView)
        }
    }

    override func layout() {
        super.layout()
        syncDocumentFrame()
    }

    private func syncDocumentFrame() {
        let viewportWidth = max(contentView.bounds.width, bounds.width)
        guard viewportWidth > 0 else { return }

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

// MARK: - iOS UIScrollView + Custom 4pt Matte `paperWhite@24%` Indicator

#if os(iOS)
private final class VaporIOSHostingScrollView<Content: View>: UIScrollView, UIScrollViewDelegate {
    private let hostingController: UIHostingController<VaporScrollDocument<Content>>
    private var hostingView: UIView { hostingController.view }
    private var lastScrollResetToken: Int = 0
    private let heightRelay = VaporScrollHeightRelay()
    private let indicatorThumbLayer = CALayer()
    private var hideIndicatorWorkItem: DispatchWorkItem?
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

        indicatorThumbLayer.backgroundColor = UIColor(
            red: 0.949,
            green: 0.949,
            blue: 0.941,
            alpha: 0.24
        ).cgColor
        indicatorThumbLayer.cornerRadius = 2
        indicatorThumbLayer.cornerCurve = .continuous
        indicatorThumbLayer.opacity = 0
        indicatorThumbLayer.zPosition = 999
        layer.addSublayer(indicatorThumbLayer)

        heightRelay.onChange = { [weak self] in
            self?.measuredWidth = nil
            self?.setNeedsLayout()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(rootView: Content, scrollToTopTrigger: Int, environment: EnvironmentValues) {
        hostingController.rootView = VaporScrollDocument(content: rootView, relay: heightRelay, environment: environment)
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

    private func updateIndicatorGeometry() {
        let viewportHeight = bounds.height
        let docHeight = contentSize.height
        guard viewportHeight > 8, docHeight > viewportHeight + 2 else {
            indicatorThumbLayer.opacity = 0
            return
        }

        let trackHeight = viewportHeight - 8
        let rawThumbHeight = max(20, (viewportHeight / docHeight) * trackHeight)
        let maxOffset = max(1, docHeight - viewportHeight)
        let progress = min(1, max(0, contentOffset.y / maxOffset))
        let thumbY = contentOffset.y + 4 + progress * max(0, trackHeight - rawThumbHeight)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        indicatorThumbLayer.frame = CGRect(
            x: bounds.width - 6,
            y: thumbY,
            width: 4,
            height: rawThumbHeight
        )
        CATransaction.commit()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateIndicatorGeometry()
        guard contentSize.height > bounds.height + 2 else { return }
        if indicatorThumbLayer.opacity < 1 {
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.08)
            indicatorThumbLayer.opacity = 1
            CATransaction.commit()
        }
        scheduleIndicatorFadeOut()
    }

    private func scheduleIndicatorFadeOut() {
        hideIndicatorWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.24)
            self.indicatorThumbLayer.opacity = 0
            CATransaction.commit()
        }
        hideIndicatorWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.65, execute: item)
    }
}
#endif

// MARK: - Cross-Platform `VaporScrollController` & `VaporSmoothScrollView`

/// Programmatic scroll controller shared by macOS (`NSScrollView`) and iOS (`UIScrollView`).
@MainActor
public final class VaporScrollController {
    #if os(macOS)
    fileprivate weak var scrollView: NSScrollView?
    #elseif os(iOS)
    fileprivate weak var scrollView: UIScrollView?
    #endif

    public init() {}

    public func scrollToTop(animated: Bool = true) {
        scrollTo(y: 0, animated: animated)
    }

    public func reveal(top: CGFloat, bottom: CGFloat) {
        #if os(macOS)
        guard let scrollView else { return }
        let visible = scrollView.contentView.bounds
        if top < visible.minY {
            scrollTo(y: top, animated: false)
        } else if bottom > visible.maxY {
            scrollTo(y: bottom - visible.height, animated: false)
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
        scrollView.needsLayout = true
        scrollView.layoutSubtreeIfNeeded()
        let clipView = scrollView.contentView
        let docHeight = scrollView.documentView?.bounds.height ?? 0
        let maxY = max(0, docHeight - clipView.bounds.height)
        let clampedY = min(max(0, y), maxY)
        let target = NSPoint(x: 0, y: clampedY)

        if animated {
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
        scrollView.setContentOffset(CGPoint(x: 0, y: clampedY), animated: animated)
        #endif
    }
}

#if os(macOS)
public struct VaporSmoothScrollView<Content: View>: NSViewRepresentable {
    public var scrollToTopTrigger: Int
    public var controller: VaporScrollController?
    private let keepsTopVisible: Bool
    @ViewBuilder public let content: () -> Content

    public init(
        scrollToTopTrigger: Int = 0,
        controller: VaporScrollController? = nil,
        keepsTopVisible: Bool = false,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.scrollToTopTrigger = scrollToTopTrigger
        self.controller = controller
        self.keepsTopVisible = keepsTopVisible
        self.content = content
    }

    public func makeNSView(context: Context) -> NSScrollView {
        let root = content()
        let scrollView = VaporHostingScrollView(rootView: root, environment: context.environment, keepsTopVisible: keepsTopVisible)
        controller?.scrollView = scrollView
        scrollView.update(rootView: root, scrollToTopTrigger: scrollToTopTrigger,
                          environment: context.environment, keepsTopVisible: keepsTopVisible)
        return scrollView
    }

    public func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard let scrollView = nsView as? VaporHostingScrollView<Content> else { return }
        controller?.scrollView = scrollView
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
        scrollView.update(rootView: root, scrollToTopTrigger: scrollToTopTrigger, environment: context.environment)
        return scrollView
    }

    public func updateUIView(_ uiView: UIScrollView, context: Context) {
        guard let scrollView = uiView as? VaporIOSHostingScrollView<Content> else { return }
        controller?.scrollView = scrollView
        scrollView.update(rootView: content(), scrollToTopTrigger: scrollToTopTrigger, environment: context.environment)
    }
}
#endif
