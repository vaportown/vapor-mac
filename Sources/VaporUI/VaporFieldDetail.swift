// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

/// A fresh random marker per edit lets the window retire stale choices without
/// receiving any selected text, comments, or source coordinates.
public struct VaporFieldDrafts: PreferenceKey {
    public static let defaultValue = Set<UUID>()
    public static func reduce(value: inout Set<UUID>, nextValue: () -> Set<UUID>) {
        value.formUnion(nextValue())
    }
}

private extension EnvironmentValues {
    @Entry var fieldDrafts = Set<UUID>()
}

/// Only navigation inside the Field uses this button. Leaving the whole record
/// belongs to the enclosing editor, including when both panes have unsent input.
struct FieldPageButton<Label: View>: View {
    @Environment(\.fieldDrafts) private var drafts
    #if os(macOS)
    @Environment(\.vaporQuoteRecovery) private var recovery
    #endif
    @State private var choice: Set<UUID>?
    let panelChoice: PanelChoice?
    let action: () -> Void
    let label: Label

    init(panelChoice: PanelChoice? = nil, action: @escaping () -> Void, @ViewBuilder label: () -> Label) {
        self.panelChoice = panelChoice
        self.action = action
        self.label = label()
    }

    init(_ title: String, action: @escaping () -> Void) where Label == Text {
        self.init(action: action) { Text(verbatim: title) }
    }

    private func activate() {
        if drafts.isEmpty { action() } else { choice = drafts }
    }

    var body: some View {
        let button = Button(action: activate) { label }
        Group {
            if let panelChoice {
                button.modifier(PanelChoiceFocus(choice: panelChoice, activate: activate))
            } else { button }
        }
        .alert("Discard unsaved changes?", isPresented: Binding(
            get: { choice != nil }, set: { if !$0 { choice = nil } }
        ), presenting: choice) { previous in
            Button("Keep editing", role: .cancel) {}
            Button("Discard edits", role: .destructive) {
                guard previous == drafts else { return }
                #if os(macOS)
                recovery?.discard()
                #endif
                action()
            }
        }
        .onChange(of: drafts) { _, _ in choice = nil }
    }
}

public struct VaporFieldVisible: PreferenceKey {
    public static let defaultValue = false
    public static func reduce(value: inout Bool, nextValue: () -> Bool) { value = nextValue() || value }
}

/// The Field owns its page and navigation while the reader moves between the panel and sheet.
@MainActor @Observable
final class FieldForumReading {
    let subject: FieldSubject
    let mode: RelayConnectionMode?
    var folded = false { didSet { if folded { leaveImage() } } }
    var choosingApp = false { didSet { if choosingApp { leaveImage() } } }
    var saving = false
    var changeFailed = false
    private(set) var tabs: ConversationPanel?
    private(set) var tab: ConversationPanel.Tab?

    func select(_ next: ConversationPanel.Tab?) {
        #if os(iOS)
        phoneRevision &+= 1
        if next != tab { beforeBrowser = next == ConversationPanel.sharedBrowser ? tab : nil }
        #endif
        choosingApp = false
        if tab?.id != next?.id || tab?.target != next?.target || tab?.app != next?.app {
            thread = next?.app == .forum ? next?.target : nil
            filter = ""
            passagesFromSession = false
        }
        tab = next
    }

    // spec[impl field.agent.visibility+2] spec[impl field.tab.forum-pinned+2]
    func apply(_ next: ConversationPanel) {
        guard tabs == nil || next.revision > (tabs?.revision ?? 0) else { return }
        let initial = tabs == nil
        let focus = next.tabs.first { $0.id == next.focus }
        let current = next.tabs.first { $0.id == tab?.id }
        let pinned = next.tabs.first(where: \.isPinned)
        let gainedPin = pinned != nil && tabs?.tabs.contains(where: \.isPinned) != true
        let requested = initial || tabs?.focus != next.focus ? focus : nil
        if requested != nil || gainedPin { folded = false }
        tabs = next
        select(requested ?? current ?? pinned ?? next.tabs.first)
    }

    #if os(iOS)
    var openedNote: MeetingNote.Opening?
    var phoneVisit: PhonePanels.Visit?
    private(set) var phoneRevision: UInt64 = 0

    func rememberOnPhone() {
        guard let tabs, phoneVisit?.subject == subject else { return }
        phoneVisit?.save(tabs, selected: tab)
    }
    private var beforeBrowser: ConversationPanel.Tab?

    // Choosing an existing tab from Apps must focus it even when the
    // most recent focus came from a direct tap on a different tab.
    func chooseOnPhone(_ result: ConversationPanel?) {
        guard let result else { changeFailed = true; return }
        changeFailed = false
        tabs = result
        select(result.tabs.first { $0.id == result.focus })
        rememberOnPhone()
    }

    func updateBrowser(_ pin: PhoneBrowserPin?) {
        guard let tabs else { return }
        let next = tabs.sharingOnPhone(pin, for: subject)
        guard next != tabs else { return }
        phoneRevision &+= 1
        self.tabs = next
        // Never navigate away from a draft, Notes, or the app picker.
        // If the shared tab itself vanished, leave the next app closed.
        guard tab == ConversationPanel.sharedBrowser, !next.tabs.contains(ConversationPanel.sharedBrowser) else { return }
        let picking = choosingApp
        select(next.tabs.first { $0 == beforeBrowser } ?? next.tabs.first { $0.id == next.focus } ?? next.tabs.first)
        choosingApp = picking
        if !picking { folded = true; expandedSheet = false }
    }
    #endif

    var expandedSheet = false
    var snapshot: ForumSnapshot? { didSet { leaveImage() } }
    var failed = false
    var refresh = 0
    // spec[impl field.forum.discussions]
    // The two Forum bindings present a single detail, including after a refresh.
    private enum Detail { case thread(String), question(String) }
    private var detail: Detail? { didSet { leaveImage() } }
    var thread: String? {
        get { if case .thread(let id) = detail { id } else { nil } }
        set { detail = newValue.map(Detail.thread) }
    }
    var question: String? {
        get { if case .question(let id) = detail { id } else { nil } }
        set { detail = newValue.map(Detail.question) }
    }
    var filter = ""
    var passagesFromSession = false
    #if os(macOS)
    var restoring: FieldQuoteRecovery.Visit?
    var record: FieldQuoteRecord?
    var openImage: UUID?
    private(set) var imagePage: UInt64 = 0
    #endif

    func leaveImage() {
        #if os(macOS)
        openImage = nil
        imagePage &+= 1
        #endif
    }

    init(_ subject: FieldSubject, mode: RelayConnectionMode?) {
        self.subject = subject
        self.mode = mode
    }

    func matches(_ record: FieldSubject?, mode: RelayConnectionMode?) -> Bool {
        guard let record, mode == self.mode, record.kind == subject.kind else { return false }
        return record.id.utf8.elementsEqual(subject.id.utf8)
            && record.project.utf8.elementsEqual(subject.project.utf8)
            && record.host.map { Data($0.utf8) } == subject.host.map { Data($0.utf8) }
    }
}

/// Navigation stays with the record when the Field opens or closes.
@MainActor
struct VaporRecordNavigation {
    var host: String?
    var backTitle = ""
    var back: (() -> Void)?
    var backDisabled = false
    var refresh: (() -> Void)?
    var refreshDisabled = false

    @ViewBuilder var controls: some View {
        if let back {
            Button(backTitle, action: back)
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                .disabled(backDisabled)
                .fixedSize()
        }
        if let host {
            Text(verbatim: host).font(VaporFont.regular(12)).foregroundStyle(VaporTheme.inkMuted)
                .lineLimit(1).truncationMode(.middle).layoutPriority(-1)
                .help(host)
        }
        Spacer(minLength: 0)
        if let refresh {
            Button(action: refresh) { VaporGlyphIcon(glyph: .refresh, size: 14) }
                #if os(iOS)
                .buttonStyle(VaporToolButtonStyle(side: 44))
                #else
                .buttonStyle(VaporToolButtonStyle())
                #endif
                .accessibilityLabel("Refresh")
                .help("Refresh")
                .disabled(refreshDisabled)
        }
    }
}

/// The person opens this read-only, project-filtered Forum on the selected record.
public struct VaporFieldDetail<Detail: View>: View {
    private struct Request: Equatable {
        let reading: ObjectIdentifier
        let refresh: Int
    }
    private let subject: FieldSubject?
    private let client: VaporClient?
    private let projects: [ProjectInfo]
    private let detail: Detail
    private var navigation: VaporRecordNavigation?
    private var header: (() -> AnyView)?
    private var browser: ((String?) -> AnyView)?

    package func panelBrowser<Browser: View>(@ViewBuilder _ make: @escaping (String?) -> Browser) -> Self {
        var view = self
        view.browser = { AnyView(make($0)) }
        return view
    }

    public func recordHeader<Header: View>(@ViewBuilder _ make: @escaping () -> Header) -> Self {
        var view = self
        view.header = { AnyView(make()) }
        return view
    }

    func recordNavigation(_ navigation: VaporRecordNavigation?) -> Self {
        var view = self
        view.navigation = navigation
        return view
    }
    @Environment(\.panelSizes) private var savedSizes
    @State private var localSizes = PanelSizes()
    private var sizes: PanelSizes { savedSizes ?? localSizes }
    @GestureState private var translation: CGFloat = 0
    @Environment(\.scenePhase) private var scene
    @State private var reading: FieldForumReading?
    @State private var drafts = Set<UUID>()
    @Environment(\.meetingNotes) private var notes
    #if os(iOS)
    @State private var sharedItem: PhonePanelOffer?
    @Environment(\.phoneSessionPanel) private var sessionPanel
    @Environment(\.phoneMissionPanels) private var missionPanels
    @Environment(\.phoneApps) private var phoneApps

    private var phoneVisit: PhonePanels.Visit? {
        guard let subject else { return nil }
        if subject.kind == .mission { return missionPanels?.mission(subject) }
        return sessionPanel?.subject == subject ? sessionPanel : nil
    }

    private var browserPin: PhoneBrowserPin?
    private var music: (() -> AnyView)?
    private var appDesign: (@MainActor (@escaping @MainActor () -> Bool, @escaping @MainActor (NativeApp) -> Bool, NearbyPanelReview.Destination) -> AnyView)?

    public func phoneAppDesign<Design: View>(
        @ViewBuilder _ make: @escaping @MainActor (@escaping @MainActor () -> Bool, @escaping @MainActor (NativeApp) -> Bool, NearbyPanelReview.Destination) -> Design
    ) -> Self {
        var view = self
        view.appDesign = { AnyView(make($0, $1, $2)) }
        return view
    }

    private var forumImage: (@MainActor (ForumImage, (@MainActor () -> Void)?) -> AnyView)?

    public func phoneForumImage<Preview: View>(
        @ViewBuilder _ make: @escaping @MainActor (ForumImage, (@MainActor () -> Void)?) -> Preview
    ) -> Self {
        var view = self
        view.forumImage = { AnyView(make($0, $1)) }
        return view
    }

    public func phoneMusic<Music: View>(@ViewBuilder _ make: @escaping () -> Music) -> Self {
        var view = self
        view.music = { AnyView(make()) }
        return view
    }

    public func phoneBrowser<Browser: View>(_ pin: PhoneBrowserPin? = nil, @ViewBuilder _ make: @escaping () -> Browser) -> Self {
        var result = panelBrowser { _ in make() }
        if pin?.subject == subject { result.browserPin = pin }
        return result
    }

    private struct PhoneNotesRequest: Equatable {
        let subject: FieldSubject
        let visit: UUID?
        let opening: MeetingNote.Opening?
    }

    private var phoneNotesRequest: PhoneNotesRequest? {
        guard let subject, let notes, let client, scene != .background,
              subject.permits(client.mode, projects: projects),
              let key = try? MeetingNote.Subject(subject) else { return nil }
        return PhoneNotesRequest(subject: subject, visit: notes.visit,
                                 opening: notes.opening?.subject == key ? notes.opening : nil)
    }
    #endif
    #if os(macOS)
    @Environment(\.conversationPanelSource) private var panelSource
    @Environment(\.panelLayoutSharing) private var panelLayoutSharing
    @Environment(\.panelLibrary) private var library
    @Environment(\.vaporQuoteRecovery) private var recovery
    @Environment(\.vaporFieldRecord) private var record
    @Environment(\.macForumImages) private var forumImages
    @Environment(\.vaporFieldQuoteAccess) private var access
    #endif

    public init(subject: FieldSubject?, client: VaporClient?, projects: [ProjectInfo], @ViewBuilder detail: () -> Detail) {
        self.subject = subject
        self.client = client
        self.projects = projects
        self.detail = detail()
    }

    private var selectedReading: FieldForumReading? {
        #if os(macOS)
        guard reading?.record == record else { return nil }
        #endif
        guard let reading, reading.matches(subject, mode: client?.mode) else { return nil }
        #if os(iOS)
        guard reading.phoneVisit == phoneVisit else { return nil }
        #endif
        return reading
    }

    public var body: some View {
        let selected = selectedReading != nil
        let open = selected && reading?.folded == false
        // The compact footer still belongs above the title after collapse.
        // A new selection cannot inherit the old record's pinned state.
        let pinned = selected && reading?.tabs?.tabs.contains(where: \.isPinned) == true
        let heightKey = subject.map(PanelSizes.Key.height)
        let preferredHeight = heightKey.flatMap { sizes.points(for: $0) }
        let allowed = open && client.map { subject?.permits($0.mode, projects: projects) == true } == true
        let tab = selected ? reading?.tab : nil
        let canRead = allowed && reading?.choosingApp != true && (tab?.localApp == .forum || reading?.tabs == nil)
            && scene != .background && (drafts.isEmpty || reading?.snapshot == nil)
        let request = canRead ? reading.map { Request(reading: ObjectIdentifier($0), refresh: $0.refresh) } : nil
        // spec[impl field.panel.above-title]
        GeometryReader { geometry in
            let available = geometry.size.height
            let height = FieldPanelLayout.height(available: available, preferred: preferredHeight)
            #if os(iOS)
            let compact = available < 380
            let sheet = open && (compact || reading?.expandedSheet == true)
            #else
            let sheet = false
            #endif
            VStack(alignment: .leading, spacing: 0) {
                if open && !sheet {
                    panel(allowed, expand: expandAction)
                        .frame(height: FieldPanelLayout.height(available: available, preferred: height + translation))
                        .clipped()
                    VaporHairline(subtle: true)
                }
                if subject != nil {
                    HStack(spacing: 0) {
                        #if os(iOS)
                        let pins = collapsedPins
                        if !pins.isEmpty, let page = selectedReading {
                            ConversationTabs(tabs: pins, selected: page.tab?.id) { tab in
                                guard page === selectedReading, page.tabs?.tabs.contains(tab) == true else { return }
                                page.select(tab)
                                page.rememberOnPhone()
                                page.folded = false
                            }
                        }
                        fieldToggle(open: open, showTitle: pins.isEmpty)
                        if !open, let subject {
                            if browserPin != nil, !pins.contains(where: { $0.localApp == .browser }) {
                                browserShortcut(for: subject, current: selected ? reading : nil)
                            }
                            FieldPageButton {
                                let page = currentPhonePanel(for: subject)
                                page.choosingApp = true
                                page.folded = false
                            } label: {
                                VaporGlyphIcon(glyph: .add, size: 16).frame(width: 44, height: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("New tab")
                            .accessibilityIdentifier("vapor.panel.new")
                        }
                        #else
                        fieldToggle(open: open)
                        #endif
                        if open && !sheet, let heightKey {
                            resizeHandle(height: height, available: available, key: heightKey)
                                .id(heightKey)
                        }
                    }
                    VaporHairline(subtle: true)
                }
                if let header {
                    header()
                } else if let navigation {
                    HStack(spacing: 8) { navigation.controls }
                        .vaporPageMargin()
                        .padding(.vertical, 4)
                }
                detail.frame(maxWidth: .infinity, maxHeight: .infinity)
                    #if os(iOS)
                    .transformEnvironment(\.vaporSessionMotionVisible) { $0 = $0 && !sheet }
                    #endif
                    .environment(\.conversationShowsBrowser, open && allowed && reading?.choosingApp != true
                                 && tab?.localApp == .browser && browser != nil)
            }
            #if os(iOS)
            .sheet(isPresented: Binding(get: { sheet }, set: { if !$0 { dismissSheet(compact: compact) } })) {
                VStack(alignment: .leading, spacing: 0) {
                    Button("Return to conversation") { dismissSheet(compact: compact) }
                        .keyboardShortcut("j", modifiers: .command)
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                        .padding(.horizontal)
                    panel(allowed)
                }
                .padding(.top).presentationDetents([.large]).presentationDragIndicator(.visible)
            }
            #endif
        }
        .environment(\.fieldDrafts, drafts)
        #if os(macOS)
        .environment(\.linkDestination, linkDestination)
        .transformPreference(VaporFieldDrafts.self) { markers in
            if open, let recovery { markers.formUnion(recovery.markers) }
        }
        .onChange(of: record, initial: true) { previous, current in
            if previous != current { reading = nil }
            guard let subject, let current, let recovery, !recovery.markers.isEmpty else { return }
            guard let client, client.mode.isLocalLoopback, subject.permits(client.mode, projects: projects) else {
                recovery.discard()
                return
            }
            guard let visit = recovery.begin(subject, record: current, access: access) else { return }
            let page = FieldForumReading(subject, mode: client.mode)
            page.record = current
            page.thread = visit.thread
            page.restoring = visit
            reading = page
        }
        .onChange(of: allowed) { _, allowed in
            if !allowed && open { recovery?.discard() }
        }
        .onChange(of: panelSource?.generation) { previous, current in
            if previous != current, reading?.tabs != nil { reading = nil }
        }
        .task(id: panelRequest) {
            guard let key = panelRequest, let panelSource else { return }
            while !Task.isCancelled {
                do {
                    let value = try await panelSource.request(key.subject, nil)
                    try Task.checkCancellation()
                    guard key == panelRequest, drafts.isEmpty else { return }
                    if let reading, reading.matches(key.subject, mode: client?.mode), reading.record == key.record {
                        reading.apply(value)
                    } else {
                        let page = FieldForumReading(key.subject, mode: client?.mode)
                        page.record = key.record
                        page.folded = true
                        page.apply(value)
                        reading = page
                    }
                } catch {
                    if Task.isCancelled { return }
                    if key == panelRequest, drafts.isEmpty, reading?.tabs != nil { reading = nil }
                }
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
            }
        }
        #else
        .onChange(of: phoneVisit, initial: true) { _, visit in
            // Restore only a collapsed strip. Opening a fresh document or
            // remote panel still requires a tap and a current access check.
            guard let visit, let pins = visit.layout else {
                if reading?.phoneVisit != visit { reading = nil }
                return
            }
            let page = FieldForumReading(visit.subject, mode: client?.mode)
            page.phoneVisit = visit
            page.apply(pins)
            page.updateBrowser(browserPin)
            page.folded = true
            reading = page
        }
        .onPreferenceChange(PhonePanelSelection.self) { sharedItem = $0 }
        .onChange(of: browserPin) { _, pin in
            if reading?.matches(subject, mode: client?.mode) == true { reading?.updateBrowser(pin) }
        }
        .task(id: phoneNotesRequest) {
            guard let request = phoneNotesRequest, let notes, let client,
                  let key = try? MeetingNote.Subject(request.subject) else { return }
            let target: String
            if let opening = request.opening {
                // A later save may already be first. If this note disappeared,
                // the reader offers All notes instead of opening a different one.
                guard opening != reading?.openedNote, let saved = opening.target(for: key) else { return }
                target = saved
            } else {
                guard reading == nil, let latest = try? await notes.list(key).first, latest.valid(for: key, hasText: false)
                else { return }
                target = latest.id
            }
            guard !Task.isCancelled, request == phoneNotesRequest, drafts.isEmpty,
                  request.opening != nil || reading == nil else { return }
            if let reading, reading.matches(request.subject, mode: client.mode), let tabs = reading.tabs {
                reading.folded = false
                reading.chooseOnPhone(tabs.openingOnPhone(key, latest: target))
                if !reading.changeFailed { reading.openedNote = request.opening }
            } else {
                let page = FieldForumReading(request.subject, mode: client.mode)
                page.phoneVisit = phoneVisit
                page.apply(.phoneNotes(for: key, latest: target))
                page.updateBrowser(browserPin)
                page.openedNote = request.opening
                // Remember a deliberate save, never the transcript target
                // or a visit that merely found a recent local note.
                if request.opening != nil { page.rememberOnPhone() }
                reading = page
            }
        }
        #endif
        .onPreferenceChange(VaporFieldDrafts.self) { drafts = $0 }
        .preference(key: VaporFieldVisible.self, value: open || pinned)
        .onChange(of: selected) { _, selected in
            if !selected && selectedReading == nil { reading = nil }
        }
        .onChange(of: allowed) { _, allowed in if !allowed && open { reading = nil } }
        .task(id: request) {
            guard let request, let reading, ObjectIdentifier(reading) == request.reading, let client else { return }
            // A single read at a time, only while this project is open. Do not
            // replace a post while the person is selecting or annotating it.
            while !Task.isCancelled {
                do {
                    let result = try await reading.subject.read(using: client, projects: projects)
                    try Task.checkCancellation()
                    guard self.reading === reading, drafts.isEmpty || reading.snapshot == nil else { return }
                    #if os(macOS)
                    if let visit = reading.restoring { recovery?.reconcile(visit, posts: result.posts) }
                    #endif
                    if reading.snapshot != result { reading.snapshot = result }
                    reading.failed = false
                } catch {
                    guard !Task.isCancelled, self.reading === reading else { return }
                    #if os(macOS)
                    if let visit = reading.restoring { recovery?.failed(visit, error: error) }
                    #endif
                    reading.snapshot = nil
                    reading.failed = true
                }
                do { try await Task.sleep(for: .seconds(reading.failed ? 30 : 10)) }
                catch { return }
            }
        }
    }

    #if os(macOS)
    private var missionModel: MissionWorkspaceModel?

    func reviewingMission(_ model: MissionWorkspaceModel) -> Self {
        var result = self
        result.missionModel = model
        return result
    }

    private struct PanelRequest: Equatable {
        let subject: FieldSubject
        let record: FieldQuoteRecord
        let generation: UInt64
    }

    private var panelRequest: PanelRequest? {
        guard scene != .background, drafts.isEmpty, let panelSource, let subject, let record,
              client?.mode == .local(.defaultLocal), SessionIdentity.same(subject.host, panelSource.host),
              subject.permits(.local(.defaultLocal), projects: projects) else { return nil }
        return PanelRequest(subject: subject, record: record, generation: panelSource.generation)
    }
    #endif

    #if os(macOS)
    private var linkDestination: LinkDestination? {
        guard let key = panelRequest, let reading, let tabs = reading.tabs, !reading.saving,
              reading.subject == key.subject, reading.record == key.record, library != nil else { return nil }
        @MainActor func present(_ next: ConversationPanel?) {
            guard self.reading === reading, key == self.panelRequest, reading.tabs == tabs, !reading.saving else { return }
            reading.folded = false
            guard let next else { reading.changeFailed = true; return }
            if let existing = tabs.tabs.first(where: { $0.id == next.focus }) {
                reading.select(existing)
            } else {
                save(next, page: reading)
            }
        }
        return LinkDestination(subject: key.subject, open: { target in
            if library?.links == true { present(tabs.pinningLink(target)) }
        }, openFile: { target in
            present(tabs.pinningFile(target))
        })
    }

    private func sharingTabs(_ page: FieldForumReading, tabs: ConversationPanel) -> AnyView? {
        guard let key = panelRequest, let source = panelSource, let panelLayoutSharing,
              let layout = try? NearbyPanelLayout(tabs, for: key.subject) else { return nil }
        return panelLayoutSharing(key.subject, layout, tabs, source) {
            panelRequest == key && selectedReading === page && !page.folded && !page.saving &&
                page.tabs == tabs && (page.choosingApp || tabs.tabs.isEmpty)
        }
    }

    private func save(_ tabs: ConversationPanel?, page: FieldForumReading) {
        guard let tabs, let key = panelRequest, let panelSource, !page.saving else { return }
        page.saving = true
        page.changeFailed = false
        Task {
            defer { page.saving = false }
            do {
                let next = try await panelSource.request(key.subject, tabs)
                guard reading === page, key == panelRequest, drafts.isEmpty else { return }
                page.apply(next)
            } catch {
                if reading === page { page.changeFailed = true }
            }
        }
    }
    #endif

    private var expandAction: (() -> Void)? {
        #if os(iOS)
        { reading?.expandedSheet = true }
        #else
        nil
        #endif
    }

    #if os(iOS)
    // A shared request can arrive while the person is reading another
    // tab. Offer a way in without focusing anything or starting a view.
    @ViewBuilder private func browserShortcut(for subject: FieldSubject, current: FieldForumReading?) -> some View {
        if current == nil || (current?.tab?.localApp != .browser || current?.choosingApp == true)
            && current?.tabs?.tabs.contains(where: { $0.localApp == .browser }) == true {
            FieldPageButton {
                let page = currentPhonePanel(for: subject)
                guard let tab = page.tabs?.tabs.first(where: { $0.localApp == .browser }) else { return }
                page.select(tab)
                page.folded = false
            } label: {
                HStack(spacing: 4) {
                    VaporGlyphIcon(glyph: .pin, size: 12)
                    Text("Browser").font(VaporFont.bold(13))
                }
                .padding(.horizontal, 8).frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Show shared Browser tab")
            .accessibilityIdentifier("vapor.panel.browser.pin")
        }
    }

    private var collapsedPins: [ConversationPanel.Tab] {
        guard let page = selectedReading, page.folded, let tabs = page.tabs else { return [] }
        let pins = tabs.tabs.filter(\.isPinned)
        // A single selected pin already labels the disclosure button.
        if pins.count == 1 && pins.first == page.tab && !page.choosingApp { return [] }
        return pins
    }

    @discardableResult
    private func currentPhonePanel(for subject: FieldSubject) -> FieldForumReading {
        if let selectedReading { return selectedReading }
        let page = FieldForumReading(subject, mode: client?.mode)
        page.phoneVisit = phoneVisit
        page.apply(phoneVisit?.layout ?? .phone(subject))
        page.updateBrowser(browserPin)
        reading = page
        return page
    }

    private func dismissSheet(compact: Bool) {
        reading?.expandedSheet = false
        if compact { collapse() }
    }
    #endif

    private func collapse() {
        // Retain the navigation position for this record. Drop the content
        // and stop fetching until a fresh access check on reopening.
        reading?.folded = true
        reading?.snapshot = nil
        reading?.failed = false
        #if os(macOS)
        reading?.restoring = nil
        #endif
    }

    // spec[impl field.panel.height]
    private func resizeHandle(height: CGFloat, available: CGFloat, key: PanelSizes.Key) -> some View {
        func adjust(_ offset: CGFloat) {
            sizes.resizeHeight(from: height, by: offset, available: available, for: key)
        }
        return Capsule().fill(VaporTheme.inkSubtle)
            .frame(width: 26, height: 3)
            .frame(width: 60, height: PanelChoice.rowHeight(32))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
                .updating($translation) { value, state, _ in state = value.translation.height }
                .onEnded { adjust($0.translation.height) })
            .modifier(VaporSelectorFocus(menu: nil) { key in
                switch key {
                case .upArrow: adjust(-32)
                case .downArrow: adjust(32)
                default: return false
                }
                return true
            })
            .accessibilityElement()
            .accessibilityLabel("Panel height")
            .accessibilityIdentifier("vapor.panel.height")
            .accessibilityValue("\(Int(height)) points")
            .accessibilityAdjustableAction { adjust($0 == .increment ? 32 : -32) }
            .help("Drag or use the arrow keys to resize the panel")
    }

    // spec[impl ui.navigation.field-shortcut+2]
    @ViewBuilder private func fieldToggle(open: Bool, showTitle: Bool = true) -> some View {
        if let subject {
            let current = selectedReading
            let title = current?.choosingApp == true ? "Apps" : current?.tab?.title ?? (current?.tabs == nil ? "Forum" : "Apps")
            let action = (open ? "Collapse " : "Expand ") + title
            FieldPageButton {
                // The host can deliver the pins after SwiftUI registers the
                // shortcut. Toggle the live reading, never a captured label.
                if let page = selectedReading {
                    if page.folded { page.folded = false }
                    else { collapse() }
                } else if reading == nil {
                    #if os(macOS)
                    reading = FieldForumReading(subject, mode: client?.mode)
                    reading?.record = record
                    #else
                    currentPhonePanel(for: subject)
                    #endif
                }
            } label: {
                HStack(spacing: 6) {
                    #if os(iOS)
                    if showTitle, browserPin != nil, current?.tab?.localApp == .browser, current?.choosingApp == false {
                        VaporGlyphIcon(glyph: .pin, size: 12).accessibilityHidden(true)
                    }
                    #endif
                    if showTitle {
                        Text(verbatim: title).font(VaporFont.regular(13)).lineLimit(1).foregroundStyle(VaporTheme.ink)
                        Spacer(minLength: 0)
                    }
                    VaporGlyphIcon(glyph: .chevronDown, size: 14)
                        .rotationEffect(.degrees(open ? 180 : 0))
                        .foregroundStyle(VaporTheme.inkMuted).accessibilityHidden(true)
                }
                .padding(.horizontal, 12)
                #if os(macOS)
                .frame(minHeight: 32)
                #else
                .frame(minWidth: 44, minHeight: 44)
                #endif
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut("j", modifiers: .command)
            .help(VaporShortcut.fieldPanel.labelling(action))
            .accessibilityLabel(action)
            .accessibilityValue(open ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("vapor.field.toggle")
        }
    }

    @ViewBuilder private func panel(_ allowed: Bool, expand: (() -> Void)? = nil) -> some View {
        #if os(iOS)
        // Offline sessions may still open a local picker and read guidance.
        // Each app separately requires its existing host or device grant.
        let visible = reading?.matches(subject, mode: client?.mode) == true
        #else
        let visible = allowed
        #endif
        if visible, let reading {
            VStack(alignment: .leading, spacing: 0) {
                if let tabs = reading.tabs {
                    HStack(spacing: 4) {
                        ConversationTabs(tabs: tabs.tabs, selected: reading.choosingApp ? nil : reading.tab?.id) { tab in
                            reading.select(tab)
                            #if os(iOS)
                            reading.rememberOnPhone()
                            #endif
                        }
                        #if os(macOS)
                        if let current = reading.tab, !reading.choosingApp {
                            FieldPageButton {
                                save(tabs.removing(current), page: reading)
                            } label: {
                                VaporGlyphIcon(glyph: .close, size: 13).frame(width: 28, height: 30)
                            }
                            .accessibilityLabel("Close " + current.title)
                        }
                        FieldPageButton {
                            reading.choosingApp.toggle()
                        } label: {
                            VaporGlyphIcon(glyph: reading.choosingApp ? .close : .add, size: 14).frame(width: 28, height: 30)
                        }
                        .disabled(tabs.tabs.isEmpty || (tabs.tabs.count >= 32 && !reading.choosingApp))
                        .accessibilityLabel(reading.choosingApp ? "Return to tab" : "New tab")
                        #else
                        if let expand {
                            Button(action: expand) {
                                Text("Expand").font(VaporFont.bold(13))
                                    .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                            }
                            .accessibilityIdentifier("vapor.panel.expand")
                        }
                        if let current = reading.tab, !reading.choosingApp {
                            if current != ConversationPanel.sharedBrowser {
                                PhoneTabOptions(reading: reading, tab: current) {
                                    selectedReading === reading
                                }
                            }
                            FieldPageButton {
                                reading.chooseOnPhone(tabs.closingOnPhone(current))
                            } label: {
                                VaporGlyphIcon(glyph: .close, size: 14).frame(width: 44, height: 44)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel("Close " + current.title)
                            .accessibilityIdentifier("vapor.panel.close")
                        }
                        if !tabs.tabs.isEmpty {
                            FieldPageButton { reading.choosingApp.toggle() } label: {
                                VaporGlyphIcon(glyph: reading.choosingApp ? .close : .add, size: 16)
                                    .frame(width: 44, height: 44).contentShape(Rectangle())
                            }
                            .accessibilityLabel(reading.choosingApp ? "Return to tab" : "New tab")
                            .accessibilityIdentifier("vapor.panel.new")
                        }
                        #endif
                    }
                    .disabled(reading.saving)
                    .buttonStyle(.plain)
                    VaporHairline(subtle: true)
                    if reading.changeFailed { Text("Couldn’t confirm the change. Check the tabs and try again.").font(VaporFont.reading(12)).padding(6) }
                }
                if let tabs = reading.tabs, reading.choosingApp || tabs.tabs.isEmpty {
                    #if os(macOS)
                    PanelAppChoices(browser: browser != nil, notes: notes != nil,
                                    layoutShare: sharingTabs(reading, tabs: tabs)) { app in
                        save(tabs.adding(app), page: reading)
                    }.disabled(reading.saving)
                    #else
                    // Present a camera from the sheet or panel itself. The scroll
                    // document has its own hosting controller and environment.
                    if allowed, let design = designPicker(reading, tabs: tabs) { design.padding(.horizontal, 12) }
                    PanelAppChoices(browser: browser != nil, offered: sharedItem?.visible(in: reading.subject)?.app,
                                    installed: allowed ? { app in
                        guard selectedReading === reading, reading.tabs == tabs,
                              reading.choosingApp || tabs.tabs.isEmpty else { return }
                        reading.chooseOnPhone(tabs.selectingOnPhone(.custom, installed: app))
                    } : nil) { app in
                        reading.chooseOnPhone(tabs.selectingOnPhone(app))
                    }
                    #endif
                } else {
                    #if os(iOS)
                    phonePage(reading, allowed: allowed)
                    #else
                    desktopPage(reading, expand: expand)
                    #endif
                }
            }
        } else {
            Text("Connect to the host with this registered project to read its Forum.")
                .font(VaporFont.reading(13)).padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    @ViewBuilder private func notePage(_ reading: FieldForumReading, tab: ConversationPanel.Tab, source: MeetingNoteSource) -> some View {
        if reading.subject.kind == .mission {
            // The shared tab can open a chooser. Only the person can choose
            // the session, and a shared target never selects a transcript.
            MissionNotesPanel(mission: reading.subject, source: source)
                .id(MissionNotesPanel.Visit(reading: reading, tab: tab, source: source))
        } else if let key = try? MeetingNote.Subject(reading.subject) {
            MeetingNotesPanel(source: source, subject: key, target: tab.target)
                .id([key.host_id, key.id, tab.id, tab.target ?? ""])
        } else {
            Text("Reconnect to this session to read Notes.").padding()
        }
    }

    #if os(iOS)
    private func showSharedItem(_ reading: FieldForumReading) {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        reading.expandedSheet = false
        collapse()
    }

    private func imagePreview(_ reading: FieldForumReading, tab: ConversationPanel.Tab) -> ForumImagePreview? {
        guard let forumImage, reading.subject.kind == .session, let snapshot = reading.snapshot else { return nil }
        let thread = reading.thread
        let offer = sharedItem
        return { image in
            guard scene == .active, let offer, offer.permits(image, in: reading.subject) else {
                return forumImage(image, nil)
            }
            return forumImage(image) {
                guard scene == .active, selectedReading === reading, !reading.folded, !reading.choosingApp,
                      reading.tab == tab, reading.snapshot == snapshot, SessionIdentity.same(reading.thread, thread),
                      offer == sharedItem, offer.open(image, in: reading.subject) else { return }
                showSharedItem(reading)
            }
        }
    }

    private func designPicker(_ reading: FieldForumReading, tabs: ConversationPanel) -> AnyView? {
        guard reading.subject.kind == .session, let visit = reading.phoneVisit else { return nil }
        let revision = reading.phoneRevision
        func current() -> Bool {
            scene != .background && selectedReading === reading && !reading.folded && drafts.isEmpty &&
                reading.tabs == tabs && reading.phoneRevision == revision && visit == phoneVisit &&
                (reading.choosingApp || tabs.tabs.isEmpty)
        }
        let destination = NearbyPanelReview.Destination(
            replacing: tabs.phoneLayoutCount, canAddApp: tabs.tabs.count < 32, current: current,
            fits: { tabs.tabs.count - tabs.phoneLayoutCount + $0.tabs.count <= 32 },
            apply: { layout in
                guard scene == .active, current(),
                      let next = tabs.acceptingOnPhone(layout, for: reading.subject) else { return false }
                reading.chooseOnPhone(next)
                reading.expandedSheet = false
                collapse()
                return true
            })
        return appDesign?(current, { app in
            guard scene == .active, current(), let next = tabs.selectingOnPhone(.custom, installed: app) else { return false }
            reading.chooseOnPhone(next)
            return true
        }, destination)
    }

    @ViewBuilder private func phonePage(_ reading: FieldForumReading, allowed: Bool) -> some View {
        if let tab = reading.tab {
            if tab.layoutOnly {
                if let tabs = reading.tabs {
                    PhoneLayoutGuide(tab: tab) {
                        guard scene == .active, selectedReading === reading, !reading.folded,
                              !reading.choosingApp, reading.tabs == tabs, reading.tab == tab else { return }
                        reading.chooseOnPhone(tabs.selectingOnPhone(tab.app))
                    }
                }
            } else if tab.app == .forum && allowed {
                ProjectForumPanel(reading: reading, client: client, expand: nil)
                    .environment(\.forumImagePreview, imagePreview(reading, tab: tab))
                    .id(ObjectIdentifier(reading))
            } else if tab.app == .music, let music {
                music().id(reading.subject)
            } else if tab.app == .notes, allowed, let notes {
                notePage(reading, tab: tab, source: notes)
            } else if tab.app == .custom, allowed, let target = tab.target {
                PinnedNativeApp(target: target, client: phoneApps ?? NativeAppsClient()).id([tab.id, target])
            } else {
                let offer = scene == .active ? sharedItem?.visible(in: reading.subject) : nil
                PhonePanelGuide(app: tab.app, session: reading.subject.kind == .session, offer: offer, open: {
                    guard scene == .active, self.reading === reading, reading.tab == tab,
                          let offer, offer == sharedItem, offer.app == tab.app, offer.open(in: reading.subject) else { return }
                    showSharedItem(reading)
                }, browser: allowed && tab.app == .browser ? browser?(nil) : nil)
            }
        }
    }
    #else
    @ViewBuilder private func desktopPage(_ reading: FieldForumReading, expand: (() -> Void)?) -> some View {
        if let tab = reading.tab, tab.app != .forum {
            if tab.app == .browser, let browser {
                browser(tab.target).id([tab.id, tab.target ?? ""])
            } else if tab.app == .browser, let missionModel {
                let visit = panelRequest
                MissionBrowserReview(model: missionModel, page: reading, tab: tab) {
                    scene == .active && visit != nil && panelRequest == visit && selectedReading === reading
                }
                .id([tab.id, tab.target ?? "", String(reading.tabs?.revision ?? 0)])
            } else if tab.app == .notes, let notes {
                notePage(reading, tab: tab, source: notes)
            } else if tab.app == .links || tab.app == .music || tab.app == .files {
                if let library, tab.app == .links && library.links {
                    LinksPanel(source: library, subject: reading.subject, target: tab.target)
                        .id([ObjectIdentifier(reading).debugDescription, tab.id, tab.target ?? ""])
                } else if let library, tab.app == .files {
                    FilesPanel(source: library, subject: reading.subject, target: tab.target)
                        .id([ObjectIdentifier(reading).debugDescription, tab.id, tab.target ?? ""])
                } else if let library, tab.app == .music {
                    MusicPanel(source: library, subject: reading.subject, tab: tab)
                        .id([ObjectIdentifier(reading).debugDescription, tab.id, tab.target ?? ""])
                } else {
                    Text("Reconnect to the host with this app.").padding()
                }
            } else if tab.app == .custom, let target = tab.target {
                if target.hasPrefix("draft-v1.") {
                    if let key = panelRequest, let source = panelSource, let panel = reading.tabs,
                       let proposal = PanelAppProposal(subject: key.subject, tab: tab) {
                        ProposedPanelApp(proposal: proposal, panel: panel, pinned: tab.isPinned,
                                         source: source, client: source.apps) {
                            scene == .active && panelRequest == key && selectedReading === reading
                                && !reading.folded && !reading.saving && !reading.choosingApp
                                && reading.tabs == panel && reading.tab == tab
                        } apply: { next in
                            reading.apply(next)
                        }
                        .id([ObjectIdentifier(reading).debugDescription, String(panel.revision), tab.id, target])
                    } else {
                        Text("This suggestion isn’t available. Ask for a new app tab.").padding()
                    }
                } else if let panelSource {
                    PinnedNativeApp(target: target, client: panelSource.apps)
                        .id([ObjectIdentifier(reading).debugDescription, tab.id, target])
                }
            } else {
                Text("This version of Vapor can’t open this tab.").font(VaporFont.reading(13)).padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        } else {
            ProjectForumPanel(reading: reading, client: client, expand: expand)
                .environment(\.forumImagePreview, reading.imagePreview(forumImages) { selectedReading === reading })
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
                    reading.leaveImage()
                }
                .onChange(of: scene) { _, scene in if scene != .active { reading.leaveImage() } }
                .onDisappear { reading.leaveImage() }
                .id(ObjectIdentifier(reading))
        }
    }
    #endif
}

private struct ProjectForumPanel: View {
    @Bindable var reading: FieldForumReading
    let client: VaporClient?
    let expand: (() -> Void)?
    #if os(macOS)
    @Environment(\.vaporFieldQuoteAccess) private var quoteAccess
    @State private var showPassages = false
    @State private var finding = false
    @State private var opened: SavedForumQuote?
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Forum").font(VaporFont.bold(13))
                Text(reading.subject.project).font(VaporFont.regular(12)).foregroundStyle(VaporTheme.inkMuted).lineLimit(1)
                Spacer()
                if let expand {
                    Button("Expand", action: expand)
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                }
                #if os(macOS)
                if client?.mode.isLocalLoopback == true, reading.snapshot != nil {
                    FieldPageButton(finding ? "Return to Forum" : "Find posts") {
                        finding.toggle()
                        showPassages = false
                        opened = nil
                    }
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                }
                if !finding, let quoteAccess, quoteAccess.matches(reading.subject), reading.snapshot != nil {
                    FieldPageButton(showPassages ? "Read Forum" : "Saved passages") { opened = nil; showPassages.toggle() }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                }
                #endif
                if reading.failed && reading.snapshot == nil {
                    Button("Retry") { reading.failed = false; reading.refresh += 1 }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                }
            }.padding(.horizontal, 12).padding(.vertical, 5)
            VaporHairline(subtle: true)
            if let snapshot = reading.snapshot {
                #if os(macOS)
                if finding, let client, client.mode.isLocalLoopback {
                    let scope = reading.subject
                    ForumPostFinder(scope: scope, client: client, snapshot: snapshot) { text, meaning in
                        try await client.searchPosts(scope, text: text, semantic: meaning)
                    }
                } else if let quoteAccess, quoteAccess.matches(reading.subject) {
                    if showPassages, let opened, let post = snapshot.posts.first(where: { $0.id == opened.selection.postId && $0.threadId == opened.selection.threadId }) {
                        FieldPassageContext(subject: reading.subject, post: post, quote: opened, access: quoteAccess,
                                            fromThisSession: reading.passagesFromSession,
                                            back: { self.opened = nil }, thread: {
                            reading.filter = ""
                            reading.thread = post.threadId
                            self.opened = nil
                            showPassages = false
                        }).modifier(FieldQuoteVisibility()).id(opened.id)
                    } else if showPassages {
                        FieldSavedPassages(subject: reading.subject, access: quoteAccess, snapshot: snapshot,
                                           fromSession: $reading.passagesFromSession,
                                           open: { opened = $0 }).modifier(FieldQuoteVisibility())
                    } else {
                        VaporForumWorkspaceView(snapshot: snapshot, selectedThreadId: $reading.thread, filter: $reading.filter,
                                                selectedQuestion: $reading.question, threadClient: client,
                                                hostId: reading.subject.host, postActions: { post in
                            AnyView(FieldQuotePicker(access: quoteAccess, subject: reading.subject, post: post,
                                                     restoring: reading.restoring, record: reading.record).id(quoteAccess.generation))
                        })
                    }
                } else { reader(snapshot) }
                #else
                reader(snapshot)
                #endif
            } else if reading.failed {
                Text("This host could not provide the Forum for this project.").font(VaporFont.reading(13)).padding()
            } else { ProgressView().padding() }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        #if os(macOS)
        .onChange(of: reading.tab) { _, _ in finding = false }
        #endif
    }
    private func reader(_ snapshot: ForumSnapshot) -> some View {
        VaporForumWorkspaceView(snapshot: snapshot, selectedThreadId: $reading.thread, filter: $reading.filter,
                                selectedQuestion: $reading.question, threadClient: client, hostId: reading.subject.host)
    }

}
