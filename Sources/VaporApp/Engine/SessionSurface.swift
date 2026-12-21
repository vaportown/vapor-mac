// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

/// The window supplies the rectangle and the current store. Observation,
/// simulation, drawing and hit testing stay inside this surface.
struct SessionSurface<Driver: SessionSurfaceDriver>: NSViewRepresentable {
    let make: () -> Driver
    let update: (Driver) -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    init(make: @escaping () -> Driver, update: @escaping (Driver) -> Void) {
        self.make = make
        self.update = update
    }

    func makeCoordinator() -> Driver { make() }

    func makeNSView(context: Context) -> VaporSceneView {
        let view = VaporSceneView(frame: .zero)
        context.coordinator.attach(view)
        return view
    }

    func updateNSView(_ view: VaporSceneView, context: Context) {
        let driver = context.coordinator
        driver.appearance(scheme: scheme, contrast: contrast)
        update(driver)
        view.requestFrame()
    }

    static func dismantleNSView(_ view: VaporSceneView, coordinator: Driver) {
        coordinator.detach()
    }
}

@MainActor
class SessionSurfaceDriver {
    private(set) var engine = VaporScene.Engine()
    let store: PoolStore
    let model: MainWindowModel
    let bindings: SessionBindings
    private(set) weak var view: VaporSceneView?
    private var appearanceKey: Appearance?

    init(store: PoolStore, model: MainWindowModel, bindings: SessionBindings? = nil) {
        self.store = store
        self.model = model
        self.bindings = bindings ?? SessionBindings(store: store, model: model)
    }

    func attach(_ view: VaporSceneView) {
        precondition(self.view == nil)
        self.view = view
        // The retained frame loop runs on every Mac. Keep the optional
        // Metal ink plane behind an explicit choice until both surfaces
        // have presentation evidence on a display.
        view.drawsOnDisplay = SceneMetalDisplay.optedIn
        view.onFrame = { [weak self] in self?.tick() }
        view.onInput = { [weak self] event in self?.receive(event) }
        view.requestFrame()
    }

    /// The scene can outlive its input client during reparenting. Detach in
    /// this order so IME or accessibility callbacks cannot act on the next one.
    func detach() {
        let prior = view
        view = nil
        prior?.onInput = nil
        prior?.onFrame = nil
        bindings.detach()
        prior?.reset()
        engine = VaporScene.Engine()
        appearanceKey = nil
    }

    private struct Appearance: Equatable {
        let scheme: ColorScheme
        let contrast: ColorSchemeContrast
        let theme: VaporAppearancePreference
        let ui: String
        let reading: String?
        let source: String
    }

    func appearance(scheme: ColorScheme, contrast: ColorSchemeContrast) {
        let theme = VaporAppearanceModel.shared
        let key = Appearance(scheme: scheme, contrast: contrast, theme: theme.preference,
                             ui: theme.interfaceFontName, reading: theme.readingFontName, source: theme.sourceFontName)
        guard appearanceKey != key else { return }
        appearanceKey = key
        view?.useVaporAppearance(scheme: scheme, contrast: contrast)
        engine.appearanceChanged()
    }

    func tick() {}
    func receive(_ event: VaporScene.Input) {}

    func paint(card: (String) -> VaporScene.Card? = { _ in nil }) {
        guard let view else { return }
#if DEBUG
        let meter = SessionGridMeasurement.active?.opening
        let grid = self is SessionGridDriver
        let parent = meter?.begin(grid ? .gridBuild : .readerBuild)
#endif
        let frame = engine.draw(card: card, typeset: view.typeset, measure: view.measure) ?? engine.last
#if DEBUG
        meter?.end(parent)
#endif
        if let frame {
#if DEBUG
            let previous = meter?.begin(grid ? .gridApply : .readerApply)
            defer { meter?.end(previous) }
#endif
            view.apply(frame)
        }
    }
}
