// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI

/// A hosting controller lays out its entire document, even inside LazyVStack.
/// Keep only the visible rows and one on either side alive. Empty space on
/// either end keeps the document height and the native scroll thumb stable.
enum VaporRowWindow {
    static func rows(_ count: Int, height: CGFloat, clip: CGRect) -> Range<Int> {
        guard count > 0, height.isFinite, height > 0, !clip.isEmpty,
              clip.minY.isFinite, clip.maxY.isFinite else { return 0..<0 }
        let first = min(CGFloat(count), max(0, floor(clip.minY / height) - 1))
        let end = min(CGFloat(count), max(0, ceil(clip.maxY / height) + 1))
        return Int(first)..<Int(end)
    }
}

#if os(iOS)
/// Fixed-height previews inside a VaporSmoothScrollView. The outer document
/// handles gestures and keyboard navigation. No nested scroller intercepts them.
public struct VaporWindowedColumn<Row: View>: View {
    let count: Int
    let height: CGFloat
    let row: (Int) -> Row
    @State private var visible: Range<Int> = 0..<1

    public init(count: Int, height: CGFloat, @ViewBuilder row: @escaping (Int) -> Row) {
        self.count = max(0, count)
        self.height = height
        self.row = row
    }

    public var body: some View {
        let range = visible.clamped(to: 0..<count)
        VStack(spacing: 0) {
            Color.clear.frame(height: CGFloat(range.lowerBound) * height)
            ForEach(range, id: \.self) { index in
                row(index).frame(height: height)
            }
            Color.clear.frame(height: CGFloat(count - range.upperBound) * height)
        }
        .background {
            Clip(count: count, height: height, visible: $visible)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

private struct Clip: UIViewRepresentable {
    let count: Int
    let height: CGFloat
    @Binding var visible: Range<Int>

    func makeUIView(context: Context) -> Observer { Observer() }

    func updateUIView(_ view: Observer, context: Context) {
        view.changed = { clip in
            let range = VaporRowWindow.rows(count, height: height, clip: clip)
            if range != visible { visible = range }
        }
        view.schedule()
    }

    static func dismantleUIView(_ view: Observer, coordinator: ()) { view.stop() }

    final class Observer: UIView {
        var changed: ((CGRect) -> Void)?
        private weak var scroll: UIScrollView?
        private var boundsObservation: NSKeyValueObservation?
        private var scheduled = false

        override func didMoveToWindow() { super.didMoveToWindow(); connect() }
        override func didMoveToSuperview() { super.didMoveToSuperview(); connect() }
        override func layoutSubviews() { super.layoutSubviews(); schedule() }
        override var center: CGPoint { didSet { schedule() } }

        func stop() {
            changed = nil
            scroll = nil
            boundsObservation = nil
        }

        private func connect() {
            var ancestor = window == nil ? nil : superview
            while let view = ancestor, !(view is UIScrollView) { ancestor = view.superview }
            scroll = ancestor as? UIScrollView
            boundsObservation = scroll?.observe(\.bounds) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.schedule() }
            }
            schedule()
        }

        func schedule() {
            guard scroll != nil, !scheduled else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                scheduled = false
                guard let scroll, window != nil else { return }
                changed?(convert(scroll.bounds, from: scroll))
            }
        }
    }
}
#endif
