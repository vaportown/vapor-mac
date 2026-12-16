// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import UniformTypeIdentifiers
import VaporMacCore

@MainActor
public struct ScopedFuelView: View {
    let instance: UUID
    let revision: UInt64
    let open: ScopedFuelOpener?
    let disclosure: ScopedFuelDisclosure?
    let field: ScopedFuelField?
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
        initialReader = approvedReader
    }

    public var body: some View {
        ScopedFuelContent(instance: instance, revision: revision, open: open, field: field, disclosure: disclosure,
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
    @State private var files: ScopedFuelFileState
    @State private var scroll = VaporScrollController()
    @State private var choosing = false
    @State private var asText = false
    private var reader: ScopedFuelReader? { files.reader }
    private var display: ScopedFuelDisplay { files.display }
    @Environment(\.scenePhase) private var scene

    init(instance: UUID, revision: UInt64, open: ScopedFuelOpener?, field: ScopedFuelField?, disclosure: ScopedFuelDisclosure?,
         restore: (() -> Void)?, reader: ScopedFuelReader?) {
        self.instance = instance
        self.revision = revision
        self.open = open
        self.disclosure = disclosure
        self.field = field
        self.restore = restore
        _files = State(initialValue: ScopedFuelFileState(reader: reader))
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
                    if open != nil {
                        Button(reader == nil ? "Open Fuel view…" : "Change Fuel view…") {
                            choosing = true
                        }
                        .disabled(!display.canChangeFile)
                        .accessibilityIdentifier("scoped-fuel-open")
                    }
                    if reader != nil, display.phase == .unavailable {
                        Button("Retry") { files.refresh = UUID() }.accessibilityIdentifier("scoped-fuel-retry")
                    }
                }
                if files.sourceError, reader != nil {
                    Text("Couldn’t open that file. The previous Fuel view remains selected.").font(VaporFont.reading(13))
                        .accessibilityIdentifier("scoped-fuel-file-error")
                }
                if (files.sourceError && reader == nil) || (reader != nil && display.phase == .unavailable) {
                    Text("Fuel view unavailable.").font(VaporFont.reading(13)).accessibilityIdentifier("scoped-fuel-state")
                } else if let series = display.series {
                    data(series)
                } else if reader == nil && files.fileID == nil {
                    Text("Choose a Fuel view approved for this host.").font(VaporFont.reading(13))
                } else {
                    Text("Reading Fuel…").accessibilityIdentifier("scoped-fuel-state")
                }
                if display.selectedPoint != nil || display.saveState == .uncertain || display.saveState == .checking {
                    fieldActions
                }
                if let disclosure, let reader, reader.usesManagedLocalHost {
                    ScopedFuelDisclosureView(access: disclosure, display: display, source: reader.source)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
        }
        .font(VaporFont.regular(14))
        .background(VaporTheme.panelBg).foregroundStyle(VaporTheme.ink)
        .buttonStyle(VaporActionButtonStyle(compact: true))
        .modifier(ScopedDocumentImporter(enabled: open != nil, choosing: $choosing, contentTypes: [.json, .data]) { url in
            files.choose(url)
        })
        .task(id: files.fileID) { await files.openFile(using: open) }
        .task(id: files.refresh) {
            guard !Task.isCancelled, let reader, scene != .background else { return }
            let chart = display
            if files.needsRead { await chart.read(reader) }
            // Fuel v1 has a bounded read and no subscription. Only a visible chart refreshes;
            // the cancelled parent task releases the in-flight request on close or background.
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                await chart.read(reader, backgroundRefresh: true)
            }
        }
        .onChange(of: display.selection) { _, _ in files.comment = "" }
        .onChange(of: scene) { _, phase in
            if phase == .active { files.refresh = UUID() }
            if phase == .background { files.stop(); files.refresh = UUID() }
        }
        .onDisappear { files.stop() }
    }

    @ViewBuilder private func data(_ series: ScopedFuelSeries) -> some View {
        Text(series.interval + " UTC").font(VaporFont.regular(12)).foregroundStyle(VaporTheme.secondaryInk)
        Text(series.quantity).font(VaporFont.bold(15)).accessibilityIdentifier("scoped-fuel-total")
        Button(asText ? "Show chart" : "Show text") { asText.toggle() }
        ForEach(series.marks.dropFirst(min(files.offset, (series.marks.count - 1) / 8 * 8)).prefix(8)) { mark in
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
                Button("Previous bins") { files.offset = max(0, files.offset - 8) }.disabled(files.offset == 0)
                Button("Next bins") { files.offset += 8 }.disabled(files.offset + 8 >= series.marks.count)
            }
        }
    }

    @ViewBuilder private var fieldActions: some View {
        if let field, reader?.usesManagedLocalHost == true {
            switch display.saveState {
            case .idle, .unavailable, .saved:
                if display.saveState == .unavailable { Text("Field preview unavailable. Review the current point again.").font(VaporFont.reading(13)) }
                if display.saveState == .saved { Text("Saved to Field.").accessibilityIdentifier("scoped-fuel-saved") }
                if display.selectedPoint != nil {
                    TextField("Field project", text: $files.project)
                        .accessibilityIdentifier("scoped-fuel-project")
                    TextField("Comment (optional)", text: $files.comment, axis: .vertical).font(VaporFont.reading(14))
                        .lineLimit(1...3).accessibilityIdentifier("scoped-fuel-comment")
                    Button("Review save to Field") {
                        guard let reader else { return }
                        files.work = Task { await display.prepare(field: field, source: reader.source, project: files.project,
                                                           comment: files.comment, instance: instance, layoutRevision: revision) }
                    }.disabled(files.project.isEmpty || files.project.utf8.count > 1024 || files.comment.utf8.count > 4096)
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
                        Button("Save to Field") { files.work = Task { await display.save(field: field, requestID: form.request_id) } }
                            .accessibilityIdentifier("scoped-fuel-confirm")
                        Button("Cancel") { display.clearPreview() }
                    }
                }
            case .saving: Text("Saving to Field…")
            case .checking: Text("Checking the save…")
            case .uncertain:
                Text("Save outcome unknown.").font(VaporFont.reading(13))
                Button("Check save status") { files.work = Task { await display.check(field: field) } }
                    .accessibilityIdentifier("scoped-fuel-check")
            }
        } else if let selected = display.selectedPoint {
            Text(verbatim: selected.interval + " UTC · " + selected.quantity).foregroundStyle(VaporTheme.secondaryInk)
                .accessibilityIdentifier("scoped-fuel-read-only")
        }
    }
}
