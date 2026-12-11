// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import UniformTypeIdentifiers
import VaporMacCore

public typealias ScopedFuelOpener = @Sendable (URL) async throws -> ScopedFuelReader

@MainActor
public struct ScopedFuelView: View {
    let instance: UUID
    let revision: UInt64
    let open: ScopedFuelOpener?
    let disclosure: ScopedFuelDisclosure?
    let field: ScopedFuelField?
    let chooseSource: (() -> Void)?
    let restore: (() -> Void)?
    private let initialReader: ScopedFuelReader?
    private struct Mount: Hashable {
        let instance: UUID
        let revision: UInt64
        let reader: UUID?
        let field: UUID?
        let disclosure: UUID?
    }

    init(instance: UUID, revision: UInt64, open: @escaping ScopedFuelOpener, field: ScopedFuelField?, disclosure: ScopedFuelDisclosure?, restore: @escaping () -> Void) {
        chooseSource = nil
        initialReader = nil
        self.instance = instance
        self.revision = revision
        self.open = open
        self.disclosure = disclosure
        self.field = field
        self.restore = restore
    }

    /// Embed a reviewed reader in another native panel. Without an independently supplied
    /// local-person capability, the panel can only select and describe the approved points.
    public init(approvedReader: ScopedFuelReader, instance: UUID, revision: UInt64, field: ScopedFuelField? = nil, disclosure: ScopedFuelDisclosure? = nil) {
        self.instance = instance
        self.revision = revision
        open = nil
        self.disclosure = disclosure
        self.field = field
        restore = nil
        chooseSource = nil
        initialReader = approvedReader
    }

    /// A phone window owns Files and the approved table edition while its data reader retires.
    public init(instance: UUID, revision: UInt64, approvedReader: ScopedFuelReader?,
                chooseSource: @escaping () -> Void, restore: @escaping () -> Void) {
        self.instance = instance
        self.revision = revision
        self.chooseSource = chooseSource
        self.restore = restore
        initialReader = approvedReader
        open = nil
        field = nil
        disclosure = nil
    }

    public var body: some View {
        ScopedFuelContent(instance: instance, revision: revision, open: open, field: field, disclosure: disclosure, chooseSource: chooseSource,
                          restore: restore, reader: initialReader)
            .id(Mount(instance: instance, revision: revision, reader: initialReader?.mountID, field: field?.mountID, disclosure: disclosure?.mountID))
    }
}

@MainActor
private struct ScopedFuelContent: View {
    let instance: UUID
    let revision: UInt64
    let open: ScopedFuelOpener?
    let disclosure: ScopedFuelDisclosure?
    let field: ScopedFuelField?
    let restore: (() -> Void)?
    let chooseSource: (() -> Void)?
    private struct SourceFile { let url: URL; let id = UUID() }
    @State private var file: SourceFile?
    @State private var reader: ScopedFuelReader?
    @State private var refresh = UUID()
    @State private var display = ScopedFuelDisplay()
    @State private var scroll = VaporScrollController()
    @State private var choosing = false
    @State private var sourceError = false
    @State private var offset = 0
    @State private var asText = false
    @State private var project = ""
    @State private var comment = ""
    @State private var work: Task<Void, Never>?
    @Environment(\.scenePhase) private var scene

    init(instance: UUID, revision: UInt64, open: ScopedFuelOpener?, field: ScopedFuelField?, disclosure: ScopedFuelDisclosure?,
         chooseSource: (() -> Void)?, restore: (() -> Void)?, reader: ScopedFuelReader?) {
        self.instance = instance
        self.revision = revision
        self.open = open
        self.disclosure = disclosure
        self.field = field
        self.restore = restore
        self.chooseSource = chooseSource
        _reader = State(initialValue: reader)
    }

    var body: some View {
        VaporSmoothScrollView(controller: scroll) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Fuel").font(VaporFont.bold(22)).accessibilityAddTraits(.isHeader)
                    Spacer()
                    if let restore {
                        Button("Return to personal table", action: restore).accessibilityIdentifier("scoped-fuel-restore")
                    }
                }
                HStack {
                    if open != nil || chooseSource != nil {
                        Button(reader == nil ? "Open Fuel view…" : "Change Fuel view…") {
                            if let chooseSource { chooseSource() } else { choosing = true }
                        }
                            .accessibilityIdentifier("scoped-fuel-open")
                    }
                    if reader != nil {
                        Button("Refresh") { refresh = UUID() }.accessibilityIdentifier("scoped-fuel-refresh")
                    }
                }
                if sourceError || (reader != nil && display.phase == .unavailable) {
                    Text("Fuel view unavailable.").accessibilityIdentifier("scoped-fuel-state")
                } else if let series = display.series {
                    data(series)
                } else if file == nil {
                    Text("Choose a Fuel view approved for this host.")
                } else {
                    Text("Reading Fuel…").accessibilityIdentifier("scoped-fuel-state")
                }
                if display.selectedPoint != nil || display.saveState == .uncertain || display.saveState == .checking {
                    fieldActions
                    if let disclosure, let reader, reader.usesManagedLocalHost, let point = display.selectedPoint {
                        ScopedFuelDisclosureView(access: disclosure, source: reader.source, mark: point)
                            .id([point.id, point.revision])
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
        }
        .font(VaporFont.regular(14))
        .background(VaporTheme.panelBg).foregroundStyle(VaporTheme.ink)
        .buttonStyle(VaporActionButtonStyle(compact: true))
        .modifier(ScopedDocumentImporter(enabled: open != nil && chooseSource == nil, choosing: $choosing, contentTypes: [.json, .data]) { url in
            stop()
            reader = nil
            refresh = UUID()
            offset = 0
            project = ""
            display = ScopedFuelDisplay()
            file = SourceFile(url: url)
            sourceError = false
        })
        .task(id: file?.id) {
            guard let current = file, let open else { return }
            do {
                let candidate = try await open(current.url)
                guard !Task.isCancelled, file?.id == current.id else { return }
                reader = candidate
                refresh = UUID()
            } catch {
                if !Task.isCancelled, file?.id == current.id { sourceError = true }
            }
        }
        .task(id: refresh) {
            guard let reader, scene != .background else { return }
            await display.read(reader)
            // Fuel v1 has a bounded read and no subscription. Only a visible chart refreshes;
            // the cancelled parent task releases the in-flight request on close or background.
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                await display.read(reader, backgroundRefresh: true)
            }
        }
        .onChange(of: display.selection) { _, _ in comment = "" }
        .onChange(of: scene) { _, phase in
            if phase == .active { refresh = UUID() }
            if phase == .background { stop(); refresh = UUID() }
        }
        .onDisappear { stop() }
    }

    private func stop() {
        work?.cancel()
        display.stop()
        comment = ""
    }

    @ViewBuilder private func data(_ series: ScopedFuelSeries) -> some View {
        Text(series.interval + " UTC").font(VaporFont.regular(12)).foregroundStyle(VaporTheme.secondaryInk)
        Text(series.quantity).font(VaporFont.bold(15)).accessibilityIdentifier("scoped-fuel-total")
        Button(asText ? "Show chart" : "Show text") { asText.toggle() }
        ForEach(series.marks.dropFirst(min(offset, (series.marks.count - 1) / 8 * 8)).prefix(8)) { mark in
            Button {
                display.select(mark)
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    Text(mark.interval).font(VaporFont.regular(12))
                    Text(mark.quantity).font(VaporFont.bold(13))
                    if !asText {
                        GeometryReader { area in
                            ZStack(alignment: .leading) {
                                Rectangle().fill(VaporTheme.secondaryInk.opacity(0.16))
                                Rectangle().fill(VaporTheme.accent).frame(width: area.size.width * mark.fractionOfPeak)
                            }
                        }.frame(height: 5).accessibilityHidden(true)
                    }
                    if asText || display.selection?.id == mark.id {
                        Text(mark.id + " / " + mark.revision).font(VaporFont.regular(11))
                    }
                }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).padding(7)
                    .background(display.selection?.id == mark.id ? VaporTheme.accent.opacity(0.14) : .clear)
                    .contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityLabel(mark.interval + " UTC. " + mark.quantity)
                .accessibilityAddTraits(display.selection?.id == mark.id ? [.isSelected] : [])
                .accessibilityIdentifier("scoped-fuel-" + mark.id)
        }
        if series.marks.count > 8 {
            HStack {
                Button("Previous bins") { offset = max(0, offset - 8) }.disabled(offset == 0)
                Button("Next bins") { offset += 8 }.disabled(offset + 8 >= series.marks.count)
            }
        }
    }

    @ViewBuilder private var fieldActions: some View {
        if let field, reader?.usesManagedLocalHost == true {
            switch display.saveState {
            case .idle, .unavailable, .saved:
                if display.saveState == .unavailable { Text("Field preview unavailable. Review the current point again.") }
                if display.saveState == .saved { Text("Saved to Field.").accessibilityIdentifier("scoped-fuel-saved") }
                if display.selectedPoint != nil {
                    TextField("Field project", text: $project)
                        .accessibilityIdentifier("scoped-fuel-project")
                    TextField("Comment (optional)", text: $comment, axis: .vertical)
                        .lineLimit(1...3).accessibilityIdentifier("scoped-fuel-comment")
                    Button("Review save to Field") {
                        guard let reader else { return }
                        work = Task { await display.prepare(field: field, source: reader.source, project: project,
                                                           comment: comment, instance: instance, layoutRevision: revision) }
                    }.disabled(project.isEmpty || project.utf8.count > 1024 || comment.utf8.count > 4096)
                        .accessibilityIdentifier("scoped-fuel-prepare")
                }
            case .preparing: Text("Preparing Field preview…")
            case .review:
                if let form = display.review, let selected = display.selectedPoint {
                    Text("Save point to " + form.source.project + " in Field").font(VaporFont.bold(15))
                    Text(form.source.host_id + " · " + selected.interval + " UTC")
                    Text(selected.quantity)
                    if !form.comment.isEmpty { Text(form.comment) }
                    HStack {
                        Button("Save to Field") { work = Task { await display.save(field: field) } }
                            .accessibilityIdentifier("scoped-fuel-confirm")
                        Button("Cancel") { display.clearPreview() }
                    }
                }
            case .saving: Text("Saving to Field…")
            case .checking: Text("Checking the save…")
            case .uncertain:
                Text("Save outcome unknown.")
                Button("Check save status") { work = Task { await display.check(field: field) } }
                    .accessibilityIdentifier("scoped-fuel-check")
            }
        } else if display.selectedPoint != nil {
            Text("Saving to Field requires permission from the host.")
                .foregroundStyle(VaporTheme.secondaryInk).accessibilityIdentifier("scoped-fuel-read-only")
        }
    }
}
