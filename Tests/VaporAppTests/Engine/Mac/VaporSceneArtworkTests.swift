// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import QuartzCore
import SwiftUI
import VaporMacCore
import VaporUI
import XCTest
@testable import VaporApp

@MainActor
final class VaporSceneArtworkTests: XCTestCase {
    private let artist = VaporSceneArtist(scheme: .light, contrast: .increased)

    // spec[verify session.grid.silhouette]
    func testAvatarUsesTheSessionSeedAndPaintsTheSameStatusInEveryDensity() throws {
        for side: CGFloat in [16, 18, 24, 32] {
            let size = CGSize(width: side + 1.5, height: side + 1.5)
            let mark = TaskMark.needsYou
            let id = "session.3"
            let item = VaporScene.Ornament.avatar(id: id, status: mark.rawValue, topic: 2, slot: 1)
            let art = try XCTUnwrap(artist.draw(item, size: size, scale: 2, selected: false))
            let pattern = try XCTUnwrap(art.layer.sublayers?.first as? CAShapeLayer)
            let path = try XCTUnwrap(pattern.path)
            let seed = EntityAvatar(kind: .session, id: id, topic: 2)
            for y in 1...5 {
                for x in 1...5 {
                    let at = CGPoint(x: side * (CGFloat(x) + 0.5) / 7, y: side * (CGFloat(y) + 0.5) / 7)
                    XCTAssertEqual(path.contains(at), seed.isLit(column: x, row: y))
                }
            }
            XCTAssertEqual(pattern.frame.width, side)
            XCTAssertEqual(pattern.contentsScale, 2)
            let dot = try XCTUnwrap(art.layer.sublayers?.last)
            XCTAssertEqual(dot.backgroundColor, NSColor(VaporTaskMarkView.dotColor(for: mark)).cgColor)
            XCTAssertEqual(dot.frame.maxX, size.width, accuracy: 0.001)
            XCTAssertEqual(dot.frame.maxY, size.height, accuracy: 0.001)
            XCTAssertEqual(dot.frame.height, side * 0.34, accuracy: 0.001)
        }
    }

    // spec[verify ui.chip.not-colour-alone]
    func testChipKeepsTextWithAndWithoutASwatchAndUsesTheChosenContrast() throws {
        let size = CGSize(width: 90, height: 18)
        let appearance = VaporSceneAppearance()
        for slot: Int? in [nil, 1] {
            let art = try XCTUnwrap(artist.draw(.chip(slot), size: size, scale: 2, selected: false))
            let label = "project/experiment"
            let layout = VaporSceneText(label, style: .label, width: size.width, limit: 1,
                                        appearance: appearance, chipInset: art.chipInset)
            let swatch = VaporProjectChip.tint(slot: slot, scheme: .light, contrast: .increased)
            XCTAssertEqual(art.layer.sublayers?.first?.backgroundColor, swatch.map { NSColor($0).cgColor })
            XCTAssertEqual(layout.inset, slot == nil ? 6 : 17)
            var lines = [Int: CATextLayer]()
            layout.draw(in: art.layer, clip: art.layer.bounds, scale: 2, layers: &lines)
            let text = try XCTUnwrap(lines[0])
            XCTAssertEqual((text.string as? NSAttributedString)?.string, label)
            XCTAssertEqual(text.truncationMode, .middle)
            XCTAssertEqual(text.frame.maxX, size.width - 6)
        }
    }

    func testOnlyTheLaunchingMarkPulsesAndReducedMotionStopsItImmediately() throws {
        let size = CGSize(width: 14, height: 15)
        let launching = VaporScene.Ornament.mark(TaskMark.launching.rawValue)
        let art = try XCTUnwrap(artist.draw(launching, size: size, scale: 2, selected: false))
        let pulse = try XCTUnwrap(art.pulse)
        XCTAssertEqual(pulse.opacity, 0)
        art.setReducedMotion(false)
        art.setReducedMotion(false)
        XCTAssertEqual(pulse.animationKeys(), ["vapor.launching"])
        let glow = try XCTUnwrap(pulse.animation(forKey: "vapor.launching") as? CABasicAnimation)
        XCTAssertEqual(glow.keyPath, "opacity")
        XCTAssertEqual(glow.duration, 0.7, accuracy: 0.001)
        XCTAssertTrue(glow.autoreverses)
        art.setReducedMotion(true)
        XCTAssertNil(pulse.animation(forKey: "vapor.launching"))
        XCTAssertEqual(pulse.opacity, 0)
        for mark: TaskMark in [.ready, .working, .needsYou, .done, .failed] {
            let item = try XCTUnwrap(artist.draw(.mark(mark.rawValue), size: size, scale: 2, selected: false))
            XCTAssertNil(item.pulse)
        }
    }

    func testProviderArtAndFallbackUseTheSamePaletteAsTheNativeIcon() throws {
        let size = CGSize(width: 14, height: 14)
        let vector = try XCTUnwrap(artist.draw(.provider("codex"), size: size, scale: 2, selected: false))
        let shape = try XCTUnwrap(vector.layer as? CAShapeLayer)
        XCTAssertNotNil(shape.path)
        XCTAssertEqual(shape.fillRule, .evenOdd)
        XCTAssertEqual(shape.fillColor, NSColor(VaporTheme.providerColor(.codex)).cgColor)
        let fallback = try XCTUnwrap(artist.draw(.provider("next"), size: size, scale: 2, selected: false))
        let text = try XCTUnwrap(fallback.layer as? CATextLayer)
        XCTAssertEqual((text.string as? NSAttributedString)?.string, VaporTheme.providerGlyph(.unknown("next")))
        let urgent = VaporScene.Ornament.card(status: TaskMark.needsYou.rawValue, topic: nil, slot: 1)
        let tile = try XCTUnwrap(artist.draw(urgent, size: CGSize(width: 210, height: 112), scale: 2, selected: true))
        XCTAssertEqual(tile.layer.borderWidth, 2)
        XCTAssertEqual(tile.layer.borderColor, NSColor(VaporTheme.warn).cgColor)
        XCTAssertEqual(tile.layer.sublayers?.last?.borderWidth, 1.5)
    }
}
