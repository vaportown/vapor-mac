// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import UniformTypeIdentifiers
import VaporMacCore
import VaporUI

// spec[impl app.music.project]
struct IOSMusicPanel: View {
    let store: IOSPoolStore
    let task: TaskRecord
    let visit: UUID
    @Environment(\.scenePhase) private var phase
    @State private var picker: Pick?
    @State private var intent: Pick?
    @State private var reading: Task<Void, Never>?
    @State private var exporting = false
    @State private var document: ProjectCopy?
    @State private var review: UUID?
    @State private var notice: String?
    @State private var failed = false

    private struct Pick: Identifiable {
        let id = UUID()
        let audioFor: UUID?
    }

    private struct ProjectCopy: FileDocument {
        static let readableContentTypes: [UTType] = [.data]
        let bytes: Data
        init(_ item: MusicProject) { bytes = item.bytes }
        init(configuration: ReadConfiguration) throws { throw CocoaError(.fileReadUnsupportedScheme) }
        func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
            FileWrapper(regularFileWithContents: bytes)
        }
    }

    private var panel: PhoneMusic.Visit? {
        guard let key = PhoneMusic.Session(task) else { return nil }
        return store.music.open(key) { [weak store, visit] in
            guard let store, store.accountVisit == visit, store.isSignedIn, !store.updateRequired,
                  !store.state.subscriptionRequired, store.selectedTab == .tasks,
                  let row = store.sessionSelection.inspected(in: store.state.filteredTasks),
                  PhoneMusic.Session(row) == key, store.sessionActivity.isCurrent(row),
                  store.macChoices.permitsMissionSession(row.hostId) else { return false }
            return key.subject.permits(store.client.mode, projects: store.state.projects)
        }
    }

    var body: some View {
        let access = panel
        let page = access?.page
        VaporSmoothScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if let access, let page, phase == .active {
                    if let notice {
                        Text(verbatim: notice).font(IOSType.reading)
                            .foregroundStyle(failed ? VaporTheme.warn : VaporTheme.inkMuted)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("ios.music.notice")
                    }
                    if let review, let take = access.take(review), let link = take.project.playerLink {
                        linkReview(take, link: link, access: access)
                    } else {
                        library(page, access: access)
                    }
                } else if phase == .active {
                    Text("Reconnect to this session and its project to use Music.")
                        .accessibilityIdentifier("ios.music.unavailable")
                }
            }
            .font(IOSType.reading).foregroundStyle(VaporTheme.ink)
            .frame(maxWidth: .infinity, alignment: .leading).padding(IOSMetric.gutter)
        }
        .privacySensitive()
        .reviewedDocumentPicker(selection: $picker, types: intent?.audioFor == nil ? [.data] : [.wav]) { pick, url in
            guard intent?.id == pick.id, let access else { return }
            picker = nil
            guard let url else { intent = nil; return }
            load(pick, access: access) { try await MusicProject.read(url, audio: pick.audioFor != nil) }
        }
        .fileExporter(isPresented: $exporting, document: document, contentType: .data, defaultFilename: "Take.vmusic") { result in
            guard document != nil, access?.page != nil else { return }
            document = nil
            if case .failure = result { report("Couldn’t save a copy. The selected take is still here.", error: true) }
            else { report("Project saved in Files.") }
        }
        .onChange(of: page != nil) { _, available in if !available { cancel() } }
        .onChange(of: phase) { _, next in if next == .background { cancel() } }
        .onDisappear(perform: cancel)
    }

    @ViewBuilder private func library(_ page: PhoneMusic.Page, access: PhoneMusic.Visit) -> some View {
        if page.takes.isEmpty {
            Text("Choose a .vmusic project from Files. Add its WAV to play it here.")
                .fixedSize(horizontal: false, vertical: true)
        }
        Button("Choose project") { choose(nil, access: access) }
            .buttonStyle(.ios(.primary))
            .accessibilityIdentifier("ios.music.import")
            .disabled(intent != nil)
        #if DEBUG && targetEnvironment(simulator)
        if store.isPreview, IOSPreview.musicFiles, let intent {
            musicExamples(intent, access: access)
        }
        #endif
        ForEach(Array(page.takes.enumerated()), id: \.element.id) { index, take in
            HStack(spacing: 8) {
                Button {
                    guard phase == .active, intent == nil else { return }
                    access.select(take.id)
                    notice = nil
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: page.focus == take.id ? "checkmark.circle.fill" : "circle")
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: "\(index + 1) · " + take.project.title)
                                .font(IOSType.headline).lineLimit(2)
                            Text(verbatim: take.project.credits).font(IOSType.caption)
                                .foregroundStyle(VaporTheme.inkMuted).lineLimit(2)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: "\(index + 1) · " + take.project.title + ", " + take.project.credits))
                .accessibilityAddTraits(page.focus == take.id ? [.isSelected] : [])
                .accessibilityIdentifier("ios.music.take.\(index)")
                if take.project.playerLink != nil {
                    Button("Link") {
                        guard phase == .active, intent == nil, access.take(take.id) != nil else { return }
                        notice = nil
                        review = take.id
                    }
                    .buttonStyle(.ios(.secondary))
                    .accessibilityLabel(Text(verbatim: "Review link for take \(index + 1), " + take.project.title))
                    .accessibilityIdentifier("ios.music.link.\(index)")
                }
            }
            .disabled(intent != nil)
        }
        if let chosen = page.selected {
            VaporHairline()
            Text(verbatim: chosen.project.score).font(VaporFont.code(13)).lineLimit(3)
                .accessibilityIdentifier("ios.music.score")
            if chosen.project.playerLink == nil {
                Text("This score can’t open in the web player. Save a copy to edit in Vapor Music.")
            }
            if let audio = chosen.audio {
                PhoneMusicPreview(audio) { access.page?.focus == chosen.id }
                    .id(chosen.id)
            } else {
                Button("Choose WAV for this take") { choose(chosen.id, access: access) }
                    .buttonStyle(.ios(.secondary))
                    .disabled(intent != nil)
                    .accessibilityIdentifier("ios.music.wav")
            }
            HStack {
                Button("Save a copy") {
                    guard phase == .active, let selected = access.page?.selected, selected.id == chosen.id else { return }
                    let copy = ProjectCopy(selected.project)
                    #if DEBUG && targetEnvironment(simulator)
                    if store.isPreview {
                        if let reopened = try? MusicProject(bytes: copy.bytes), reopened.bytes == selected.project.bytes {
                            report(reopened.score)
                        }
                        return
                    }
                    #endif
                    document = copy
                    exporting = true
                }
                .buttonStyle(.ios(.secondary))
                .accessibilityIdentifier("ios.music.export")
                Button("Remove") {
                    guard phase == .active, access.page?.focus == chosen.id else { return }
                    access.remove(chosen.id)
                    notice = nil
                }
                .buttonStyle(.ios(.ghost))
                .accessibilityIdentifier("ios.music.remove")
            }
            .disabled(intent != nil)
        } else if let site = URL(string: "https://vapor.town/music") {
            Link("Open Vapor Music on the web", destination: site)
                .buttonStyle(.ios(.secondary))
                .accessibilityIdentifier("vapor.panel.music.web")
        }
        Text("Takes stay in this session until you sign out or quit Vapor. Your originals stay in Files.")
            .font(IOSType.caption).foregroundStyle(VaporTheme.inkMuted)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func linkReview(_ take: PhoneMusic.Take, link: String, access: PhoneMusic.Visit) -> some View {
        Text(verbatim: take.project.title).font(IOSType.headline)
        Text("Anyone with this link can read and play this score. Credits and audio stay on your iPhone.")
            .fixedSize(horizontal: false, vertical: true)
        HStack {
            Button("Copy player link") {
                guard phase == .active, review == take.id,
                      let selected = access.take(take.id)?.project.playerLink, selected == link else { return }
                #if DEBUG && targetEnvironment(simulator)
                if store.isPreview {
                    report(selected)
                    return
                }
                #endif
                UIPasteboard.general.setItems([[UTType.plainText.identifier: selected]], options: [.localOnly: true])
                report("Player link copied.")
            }
            .buttonStyle(.ios(.primary))
            .accessibilityIdentifier("ios.music.copy")
            Button("Back") { review = nil; notice = nil }
                .buttonStyle(.ios(.secondary))
                .accessibilityIdentifier("ios.music.back")
        }
        Text(verbatim: link).font(VaporFont.code(13))
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("ios.music.url")
    }

    private func choose(_ audioFor: UUID?, access: PhoneMusic.Visit) {
        guard phase == .active, intent == nil, let page = access.page,
              audioFor == nil || page.focus == audioFor else { return }
        notice = nil
        let pick = Pick(audioFor: audioFor)
        intent = pick
        #if DEBUG && targetEnvironment(simulator)
        if store.isPreview, IOSPreview.musicFiles { return }
        #endif
        picker = pick
    }

    private func load(_ pick: Pick, access: PhoneMusic.Visit, read: @escaping () async throws -> Data) {
        guard phase == .active, intent?.id == pick.id, access.page != nil else { cancel(); return }
        reading = Task { @MainActor in
            defer { if intent?.id == pick.id { intent = nil; reading = nil } }
            do {
                let bytes = try await read()
                guard !Task.isCancelled, phase == .active, intent?.id == pick.id, access.page != nil else { return }
                if let id = pick.audioFor {
                    try access.attach(bytes, to: id)
                } else {
                    let project = try MusicProject(bytes: bytes)
                    let repeated = access.page?.takes.contains(where: { $0.project.bytes == bytes }) == true
                    try access.keep(project)
                    if repeated { report("This take is already open.") }
                }
            } catch {
                guard !Task.isCancelled, phase == .active, intent?.id == pick.id, access.page != nil else { return }
                if (error as? CocoaError)?.code == .fileWriteOutOfSpace {
                    report("Remove another take to make room, then choose the file again.", error: true)
                } else {
                    report(pick.audioFor == nil ? "Couldn’t open the project. Choose a complete .vmusic file."
                           : "Choose the WAV exported by Vapor Music for this take.", error: true)
                }
            }
        }
    }

    private func report(_ text: String, error: Bool = false) { notice = text; failed = error }

    private func cancel() {
        reading?.cancel()
        reading = nil
        picker = nil
        intent = nil
        exporting = false
        document = nil
        review = nil
        notice = nil
    }
}

#if DEBUG && targetEnvironment(simulator)
private extension IOSMusicPanel {
    /// Replace the Files presentation with synthetic bytes on the dedicated
    /// runner. The panel still verifies the projects and plays real PCM.
    @ViewBuilder private func musicExamples(_ pick: Pick, access: PhoneMusic.Visit) -> some View {
        if pick.audioFor != nil {
            Button("Sample WAV") { load(pick, access: access) { Self.sampleWAV() } }
                .buttonStyle(.ios(.secondary))
                .accessibilityIdentifier("ios.music.sample.wav")
        } else {
            ForEach(["Original", "Edit", "Incomplete"], id: \.self) { name in
                Button(name) {
                    let data: String = switch name {
                    case "Original":
                        #"{"version":1,"score":"v19.Spring/tempo=165/keys:ep/A=chords:Am;keys:1-3-5-3-","credits":[{"section":0,"part":"keys","source":"self-reported","model":"Studio"}]}"#
                    case "Edit":
                        #"{"version":1,"score":"v19.Spring-Edit/tempo=165/keys:ep/A=chords:Am;keys:5-3-1-3-","credits":[]}"#
                    default:
                        #"{"version":1,"score":"unfinished"#
                    }
                    load(pick, access: access) { Data(data.utf8) }
                }
                .buttonStyle(.ios(.secondary))
                .accessibilityIdentifier("ios.music.sample." + name)
            }
        }
    }

    static func sampleWAV() -> Data {
        let frames = 44_100 * 30
        var data = Data(repeating: 0, count: 44 + frames * 4)
        data.replaceSubrange(0..<4, with: "RIFF".utf8)
        data.replaceSubrange(8..<16, with: "WAVEfmt ".utf8)
        data.replaceSubrange(36..<40, with: "data".utf8)
        for (start, value) in [(4, data.count - 8), (16, 16), (20, 0x20001), (24, 44_100),
                               (28, 176_400), (32, 0x100004), (40, frames * 4)] {
            withUnsafeBytes(of: UInt32(value).littleEndian) { data.replaceSubrange(start..<start + 4, with: $0) }
        }
        let tones = [220.0, 261.63, 329.63, 261.63]
        data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            let samples = buffer.bindMemory(to: Int16.self)
            for index in 0..<frames {
                let tone = tones[index / 22_050 % tones.count]
                let sample = Int16(1_000 * sin(2 * Double.pi * tone * Double(index % 22_050) / 44_100))
                samples[22 + index * 2] = sample
                samples[23 + index * 2] = sample
            }
        }
        return data
    }
}
#endif
