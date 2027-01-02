// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import CoreLocation
import SwiftUI
import UserNotifications
import VaporMacCore
import VaporUI

/// iOS owns the circular region. A fresh, authenticated tap sends only the saved command.
@MainActor @Observable
final class IOSPlaceMonitor: NSObject, @preconcurrency CLLocationManagerDelegate {
    static let shared = IOSPlaceMonitor()
    nonisolated static let category = "vapor.place"
    nonisolated static let confirm = "vapor.place.confirm"
    private let center = UNUserNotificationCenter.current()
    private let key = "vapor.place.reminders"
    private var manager: CLLocationManager?
    @ObservationIgnored private var deadline: Task<Void, Never>?
    private var pending: UUID?
    private var saving: UUID?
    var finding: Bool { pending != nil }
    var busy: Bool { finding || saving != nil }
    private(set) var needsSettings = false
    private var arrival = true
    private var requesting = false
    private(set) var status: String?
    var commandResult: String?
    struct Reminder: Codable {
        let identifier: UUID
        let arrival: Bool
        var lastDelivery: Date?
    }
    private(set) var rules: [String: Reminder] = UserDefaults.standard.data(forKey: "vapor.place.reminders")
        .flatMap { try? JSONDecoder().decode([String: Reminder].self, from: $0) } ?? [:]

    private func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(rules), forKey: key)
    }

    private func unschedule(_ identifier: String) {
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
    }

    func remove(_ id: UUID) {
        if pending == id { interrupt() }
        guard let reminder = rules[id.uuidString] else { return }
        if saving == reminder.identifier { saving = nil }
        rules[id.uuidString] = nil
        if !busy {
            needsSettings = false
            status = "Reminder removed."
        }
        save()
        unschedule(reminder.identifier.uuidString)
    }

    func reconcile() {
        guard let active = IOSMissionAutomations.shared.activeIDs else { return }
        for id in rules.keys.compactMap(UUID.init(uuidString:)) where !active.contains(id) { remove(id) }
    }

    func reset() {
        cancel()
        for id in rules.keys.compactMap(UUID.init(uuidString:)) { remove(id) }
        needsSettings = false
        status = nil
        commandResult = nil
    }

    func interrupt() {
        guard finding else { return }
        cancel()
        status = "Location check cancelled. No reminder was added."
    }

    private func cancel() {
        deadline?.cancel()
        deadline = nil
        manager?.delegate = nil
        manager?.stopUpdatingLocation()
        manager = nil
        pending = nil
        requesting = false
    }

    func start(_ id: UUID, arrival: Bool) {
        guard !busy, rules[id.uuidString] == nil else { return }
        needsSettings = false
        pending = id
        self.arrival = arrival
        status = "Finding your location…"
        let reader = CLLocationManager()
        manager = reader
        reader.delegate = self
        if reader.authorizationStatus == .notDetermined { reader.requestWhenInUseAuthorization() }
        else { locationManagerDidChangeAuthorization(reader) }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard manager === self.manager, manager.authorizationStatus != .notDetermined else { return }
        guard [.authorizedAlways, .authorizedWhenInUse].contains(manager.authorizationStatus),
              manager.accuracyAuthorization == .fullAccuracy else {
            needsSettings = true
            status = "Allow precise location while using Vapor in iOS Settings to set a reminder."
            cancel()
            return
        }
        guard !requesting else { return }
        requesting = true
        // Let the person take as much time as they need in the permission sheet.
        deadline = Task { [weak self, weak manager] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            guard let self, let manager, manager === self.manager else { return }
            self.status = "Location check timed out. Try again outdoors."
            self.cancel()
        }
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        manager.requestLocation()
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard manager === self.manager else { return }
        status = "Could not locate this phone. Try again outdoors."
        cancel()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard manager === self.manager, requesting, let id = pending else { return }
        guard let location = locations.last, CLLocationCoordinate2DIsValid(location.coordinate),
              PhoneInterruption.acceptsLocation(accuracy: location.horizontalAccuracy,
                                                measured: location.timestamp, now: Date()) else {
            status = "No recent fix within 100 metres. Try again outdoors."
            cancel()
            return
        }
        manager.delegate = nil
        manager.stopUpdatingLocation()
        let entering = arrival
        let identifier = UUID()
        let region = CLCircularRegion(center: location.coordinate, radius: 200, identifier: identifier.uuidString)
        region.notifyOnEntry = entering
        region.notifyOnExit = !entering
        let trigger = UNLocationNotificationTrigger(region: region, repeats: true)
        Task {
            guard manager === self.manager else { return }
            let settings = await center.notificationSettings()
            guard manager === self.manager else { return }
            guard settings.authorizationStatus == .authorized else {
                needsSettings = true
                status = "Allow notifications in iOS Settings to receive reminders."
                cancel()
                return
            }
            guard let grant = IOSMissionAutomations.shared.available.first(where: { $0.id == id }) else {
                status = "This action is no longer available. Check Mission actions."
                cancel()
                return
            }
            let content = UNMutableNotificationContent()
            content.categoryIdentifier = Self.category
            // spec[impl notification.push.no-agent-text]
            content.title = "Mission reminder"
            content.body = "\(grant.action.title) · \(grant.label). Confirm within five minutes."
            let request = UNNotificationRequest(identifier: identifier.uuidString, content: content, trigger: trigger)
            rules[id.uuidString] = Reminder(identifier: identifier, arrival: entering)
            save()
            saving = identifier
            status = "Saving reminder…"
            cancel()
            do {
                try await center.add(request)
                guard rules[id.uuidString]?.identifier == identifier else {
                    unschedule(identifier.uuidString)
                    return
                }
                saving = nil
                status = "Reminder saved on this phone."
            } catch {
                guard rules[id.uuidString]?.identifier == identifier else { return }
                remove(id)
                status = "iOS could not save this reminder."
            }
        }
    }

    func respond(_ identifier: UUID, delivered: Date) async {
        guard let (key, reminder) = rules.first(where: { $0.value.identifier == identifier }),
              let id = UUID(uuidString: key), delivered > (reminder.lastDelivery ?? .distantPast),
              let grant = IOSMissionAutomations.shared.available.first(where: { $0.id == id }),
              PhoneInterruption.acceptsReminder(delivered: delivered, now: Date(), issued: grant.issued, expires: grant.expires)
        else { commandResult = "Reminder expired. Check Mission actions."; return }
        rules[key]?.lastDelivery = delivered
        save()
        do {
            try await IOSMissionAutomations.shared.perform(id: id)
            commandResult = "The host accepted the Mission command."
        } catch { commandResult = error.localizedDescription }
    }
}

struct IOSPlaceSettings: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    private let places = IOSPlaceMonitor.shared
    @State private var selected: UUID?
    var body: some View {
        let grants = IOSMissionAutomations.shared.available
        if !grants.isEmpty || !places.rules.isEmpty {
            IOSGroup(title: "Places") {
                Text("iOS can remind you when you cross a 200 metre circle around this phone’s current position. The lock screen can show your action label. Confirm within five minutes to send the command. The location stays on this phone.")
                    .font(IOSType.caption).padding(14)
                ForEach(grants) { grant in
                    IOSRowDivider()
                    if let arrival = places.rules[grant.id.uuidString]?.arrival {
                        IOSActionRow(title: grant.label, detail: arrival ? "Remove arrival" : "Remove departure") {
                            places.remove(grant.id)
                        }
                    } else {
                        IOSActionRow(title: grant.label, detail: "Set reminder") { selected = grant.id }
                            .disabled(places.busy)
                    }
                }
                if !places.rules.isEmpty {
                    IOSActionRow(title: "Remove all place reminders", tint: VaporTheme.err) { places.reset() }
                }
                if let status = places.status { Text(status).font(IOSType.caption).padding(14) }
                if places.finding {
                    IOSActionRow(title: "Cancel location check") { places.interrupt() }
                } else if places.needsSettings {
                    IOSActionRow(title: "Open iOS Settings", chevron: true) {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                }
            }
            .confirmationDialog("Set a reminder here?", isPresented: Binding(get: { selected != nil },
                set: { if !$0 { selected = nil } }), presenting: selected) { id in
                Button("When I arrive") { places.start(id, arrival: true) }
                Button("When I leave") { places.start(id, arrival: false) }
            }
            .onAppear { places.reconcile() }
            .onDisappear { places.interrupt() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background { places.interrupt() }
            }
            .onChange(of: places.status) { _, message in
                if scenePhase == .active, let message { AccessibilityNotification.Announcement(message).post() }
            }
        }
    }
}
