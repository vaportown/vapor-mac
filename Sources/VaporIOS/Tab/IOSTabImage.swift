// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CoreGraphics
import Foundation
import VaporTabLink

typealias IOSTabImage = TabImage

/// Maps the visible image, including the local zoom and pan, to the top-left origin of the remote tab.
struct IOSTabViewport: Equatable {
    let bounds: CGSize
    let rect: CGRect
    private let travel: CGSize

    /// Pan is a fraction of the available travel. Start at the reading edge, center axes that fit,
    /// and keep the same place when the reader increases magnification.
    init(bounds: CGSize, image: CGSize, zoom: CGFloat, pan: CGSize) {
        self.bounds = bounds
        guard bounds.width > 0, bounds.height > 0, image.width > 0, image.height > 0 else {
            rect = .zero
            travel = .zero
            return
        }
        let scale = min(bounds.width / image.width, bounds.height / image.height) * zoom
        let width = image.width * scale, height = image.height * scale
        travel = CGSize(width: max(0, width - bounds.width), height: max(0, height - bounds.height))
        rect = CGRect(x: max(0, (bounds.width - width) / 2) - travel.width * pan.width,
                      y: max(0, (bounds.height - height) / 2) - travel.height * pan.height,
                      width: width, height: height)
    }

    func panned(by distance: CGSize) -> CGSize {
        CGSize(width: travel.width > 0 ? min(1, max(0, -(rect.minX + distance.width) / travel.width)) : 0,
               height: travel.height > 0 ? min(1, max(0, -(rect.minY + distance.height) / travel.height)) : 0)
    }

    func point(_ location: CGPoint) -> CGPoint? {
        guard !rect.isEmpty, CGRect(origin: .zero, size: bounds).contains(location), rect.contains(location) else { return nil }
        let x = (location.x - rect.minX) / rect.width, y = (location.y - rect.minY) / rect.height
        guard (0..<1).contains(x), (0..<1).contains(y) else { return nil }
        return CGPoint(x: x, y: y)
    }
}
