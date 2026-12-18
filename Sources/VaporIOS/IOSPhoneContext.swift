// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import ContactsUI
import CoreLocation
import EventKitUI
import Network
import SwiftUI
import VaporMacCore
import VaporUI

/// spec[ref writing.body.exact] Keep the reading separate from the person's Markdown.
/// Only an explicit tap starts a read. Cancel the read when the draft leaves
/// the screen and discard late results, including those from a previous picker.
struct IOSPhoneContext: View {
    let isPreview: Bool
    let hasDestination: Bool
    let stillCurrent: () -> Bool
    let insert: (String) -> Void
    @Environment(\.scenePhase) private var phase
    @State private var expanded = false
    @State private var preview: String?
    @State private var error: String?
    @State private var request: UUID?
    @State private var location: PhoneLocation?
    @State private var network: NWPathMonitor?
    @State private var calendarTask: Task<Void, Never>?
    @State private var editor: Editor?

    private struct Editor: Identifiable {
        let id: UUID
        let isContact: Bool
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !expanded {
                Button("Phone context…") { expanded = true }
                    .accessibilityIdentifier("vapor.context.open")
            } else {
                if let preview {
                    Text(verbatim: preview).font(IOSType.body).privacySensitive()
                    Text("Your paired host can share this text with Anthropic, OpenAI, or Google when the session starts or switches providers. It may appear in history and trails. Removing it cannot recall sent copies.")
                        .font(IOSType.caption)
                    if !hasDestination { Text("Choose a computer before adding this reading.").font(IOSType.caption) }
                    Button("Add to preview") {
                        guard hasDestination, stillCurrent() else { close(); return }
                        insert(preview)
                        close()
                    }
                    .buttonStyle(.ios(.primary, fill: true))
                    .disabled(!hasDestination)
                    .accessibilityIdentifier("vapor.context.add")
                } else if request != nil {
                    Text("Reading phone context…").font(IOSType.meta)
                } else {
                    if let error { Text(error).font(IOSType.caption).foregroundStyle(VaporTheme.err) }
                    if !isPreview {
                        choices
                    } else {
                        #if DEBUG && targetEnvironment(simulator)
                        // Keep permission requests and device data out of the interactive fixture.
                        Button("Time zone") { preview = "Time zone UTC" }
                        #endif
                    }
                }
                Button("Cancel", action: close).buttonStyle(.ios(.ghost))
            }
        }
        .buttonStyle(.ios(.secondary, fill: true))
        .disabled(phase != .active)
        .fullScreenCover(item: $editor) { selection in
            if selection.isContact {
                PhoneContactPicker { name, error in
                    finish(selection.id, value: name, error: error)
                }
            } else {
                PhoneEventEditor { finish(selection.id) }
            }
        }
        .onChange(of: phase) { _, next in
            // Keep an unfinished event in the system editor when switching apps.
            if next == .background, editor?.isContact != false { close() }
        }
        .onDisappear {
            if editor == nil { close() }
        }
        .task(id: request) {
            guard let request, location != nil || network != nil else { return }
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            finish(request, error: "The reading timed out. Try again or type the details.")
        }
    }

    @ViewBuilder private var choices: some View {
        Text("Preview one reading. You can also type a place in your prompt.").font(IOSType.caption)
        Button("Approximate location") { locate(precise: false) }
        Button("Precise location") { locate(precise: true) }
        Button("Choose a contact name…") { if let id = begin() { editor = Editor(id: id, isContact: true) } }
        Button("Time zone") { if stillCurrent() { preview = "Time zone " + TimeZone.current.identifier } }
        Button("Battery and charging") { if stillCurrent() { battery() } }
        Button("Network connection") { connection() }

        Text("Share availability").font(IOSType.bodyBold)
        Button("Available") { preview = "Available as of " + Date().ISO8601Format() }
        Button("Busy for 30 minutes") { preview = "Busy until " + Date(timeIntervalSinceNow: 1800).ISO8601Format() }
        Text("Checking busy time requires full calendar access. Vapor reads timed events on this device and previews only your availability.")
            .font(IOSType.caption)
        Button("Check busy time") {
            guard let id = begin() else { return }
            calendarTask = Task {
                guard !Task.isCancelled, request == id, stillCurrent() else { return }
                let value = await Self.calendarAvailability()
                guard !Task.isCancelled else { return }
                finish(id, value: value, error: value == nil ? "Calendar access is unavailable. Choose a status above or allow full access in Settings." : nil)
            }
        }
        Text("Calendar").font(IOSType.bodyBold)
        Text("The event editor saves directly to your calendar. It adds nothing to the prompt.").font(IOSType.caption)
        Button("Create calendar event…") { if let id = begin() { editor = Editor(id: id, isContact: false) } }
    }

    private func begin() -> UUID? {
        guard !isPreview, phase == .active, stillCurrent(), request == nil else { return nil }
        let id = UUID()
        error = nil
        request = id
        return id
    }

    private func reset() {
        request = nil
        editor = nil
        calendarTask?.cancel()
        calendarTask = nil
        location?.cancel()
        location = nil
        network?.cancel()
        network = nil
    }

    private func close() {
        reset()
        expanded = false
        preview = nil
        error = nil
    }

    private func finish(_ id: UUID, value: String? = nil, error: String? = nil) {
        guard request == id else { return }
        guard stillCurrent() else { close(); return }
        reset()
        preview = value
        self.error = error
    }

    private func locate(precise: Bool) {
        guard let id = begin() else { return }
        let reader = PhoneLocation(precise: precise) { value, error in finish(id, value: value, error: error) }
        location = reader
        reader.start()
    }

    private func battery() {
        let device = UIDevice.current
        let enabled = device.isBatteryMonitoringEnabled
        device.isBatteryMonitoringEnabled = true
        defer { device.isBatteryMonitoringEnabled = enabled }
        let level = device.batteryLevel
        guard (0...1).contains(level) else {
            error = "Battery status is unavailable on this device. Type the details in your prompt."
            return
        }
        let status: String
        switch device.batteryState {
        case .unplugged: status = "unplugged"
        case .charging: status = "charging"
        case .full: status = "full"
        default: status = "charging status unknown"
        }
        preview = "Battery \(Int((level * 100).rounded()))%, \(status) at \(Date().ISO8601Format())"
    }

    private func connection() {
        guard let id = begin() else { return }
        let monitor = NWPathMonitor()
        network = monitor
        monitor.pathUpdateHandler = { path in
            let status: String
            if path.status != .satisfied { status = "unavailable" }
            else if path.usesInterfaceType(.wifi) { status = "Wi-Fi" }
            else if path.usesInterfaceType(.cellular) { status = "cellular" }
            else { status = "connected" }
            Task { @MainActor in finish(id, value: "Network \(status) at \(Date().ISO8601Format())") }
        }
        monitor.start(queue: .main)
    }

    nonisolated private static func calendarAvailability() async -> String? {
        let store = EKEventStore()
        guard (try? await store.requestFullAccessToEvents()) == true, !Task.isCancelled else { return nil }
        let now = Date()
        let limit = now.addingTimeInterval(86400)
        let predicate = store.predicateForEvents(withStart: now, end: limit, calendars: nil)
        let blocks = store.events(matching: predicate).compactMap { event -> DateInterval? in
            guard !event.isAllDay, event.availability != .free, event.status != .canceled,
                  !(event.attendees ?? []).contains(where: { $0.isCurrentUser && $0.participantStatus == .declined }),
                  let start = event.startDate, let end = event.endDate, start < end else { return nil }
            return DateInterval(start: start, end: end)
        }
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return nil }
        guard let end = PhoneContext.busyUntil(blocks, at: now) else {
            return "No timed calendar block at " + now.ISO8601Format()
        }
        if end >= limit { return "Calendar busy through at least " + limit.ISO8601Format() }
        return "Calendar busy until " + end.ISO8601Format()
    }
}

@MainActor private final class PhoneLocation: NSObject, @preconcurrency CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private let precise: Bool
    private let complete: (String?, String?) -> Void
    private var requested = false

    init(precise: Bool, complete: @escaping (String?, String?) -> Void) {
        self.precise = precise
        self.complete = complete
    }

    func start() {
        manager.delegate = self
        if manager.authorizationStatus == .notDetermined { manager.requestWhenInUseAuthorization() }
        else { locationManagerDidChangeAuthorization(manager) }
    }

    func cancel() {
        manager.delegate = nil
        manager.stopUpdatingLocation()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        switch manager.authorizationStatus {
        case .notDetermined: return
        case .authorizedAlways, .authorizedWhenInUse:
            guard !precise || manager.accuracyAuthorization == .fullAccuracy else {
                complete(nil, "Precise location is off. Choose approximate location or enable precise access in Settings.")
                return
            }
            guard !requested else { return }
            requested = true
            manager.desiredAccuracy = precise ? kCLLocationAccuracyNearestTenMeters : kCLLocationAccuracyKilometer
            manager.requestLocation()
        default: complete(nil, "Location access is off. Type a place or allow location in Settings.")
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let reading = locations.last,
              manager.authorizationStatus == .authorizedAlways || manager.authorizationStatus == .authorizedWhenInUse,
              !precise || manager.accuracyAuthorization == .fullAccuracy,
              let value = PhoneContext.location(latitude: reading.coordinate.latitude, longitude: reading.coordinate.longitude,
                                                accuracy: reading.horizontalAccuracy, timestamp: reading.timestamp,
                                                now: Date(), precise: precise) else {
            complete(nil, "No recent location is available. Try again or type a place.")
            return
        }
        complete(value, nil)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        complete(nil, "Location is unavailable. Try again or type a place.")
    }
}

private struct PhoneContactPicker: UIViewControllerRepresentable {
    let finished: (String?, String?) -> Void

    final class Coordinator: NSObject, CNContactPickerDelegate {
        let finish: (String?, String?) -> Void
        init(_ finish: @escaping (String?, String?) -> Void) { self.finish = finish }
        func contactPickerDidCancel(_ picker: CNContactPickerViewController) { finish(nil, nil) }
        func contactPicker(_ picker: CNContactPickerViewController, didSelect contact: CNContact) {
            let name = PhoneContext.contactName(CNContactFormatter.string(from: contact, style: .fullName) ?? "")
            finish(name, name == nil ? "This name is unavailable or too long. Type a name in your prompt." : nil)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(finished) }
    func makeUIViewController(context: Context) -> CNContactPickerViewController {
        let picker = CNContactPickerViewController()
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: CNContactPickerViewController, context: Context) {}
}

private struct PhoneEventEditor: UIViewControllerRepresentable {
    let finished: () -> Void

    final class Coordinator: NSObject, EKEventEditViewDelegate {
        let finish: () -> Void
        init(_ finish: @escaping () -> Void) { self.finish = finish }
        func eventEditViewController(_ controller: EKEventEditViewController, didCompleteWith action: EKEventEditViewAction) {
            finish()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(finished) }
    func makeUIViewController(context: Context) -> EKEventEditViewController {
        let editor = EKEventEditViewController()
        editor.eventStore = EKEventStore()
        editor.editViewDelegate = context.coordinator
        return editor
    }
    func updateUIViewController(_ controller: EKEventEditViewController, context: Context) {}
}
