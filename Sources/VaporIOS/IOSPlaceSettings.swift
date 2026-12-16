// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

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
    private var pending: UUID?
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
        if pending == id { cancel() }
        guard let reminder = rules[id.uuidString] else { return }
        rules[id.uuidString] = nil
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
        status = nil
        commandResult = nil
    }

    func cancel() {
        manager?.delegate = nil
        manager = nil
        pending = nil
        requesting = false
    }

    func start(_ id: UUID, arrival: Bool) {
        cancel()
        guard rules[id.uuidString] == nil else { return }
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
        guard manager === self.manager, !requesting, manager.authorizationStatus != .notDetermined else { return }
        guard [.authorizedAlways, .authorizedWhenInUse].contains(manager.authorizationStatus),
              manager.accuracyAuthorization == .fullAccuracy else {
            status = "Allow precise location while using Vapor in iOS Settings to set a reminder."
            cancel()
            return
        }
        requesting = true
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        manager.requestLocation()
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard manager === self.manager else { return }
        status = "Could not locate this phone. Try again outdoors."
        cancel()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard manager === self.manager, let id = pending else { return }
        guard let location = locations.last, (0...100).contains(location.horizontalAccuracy),
              abs(location.timestamp.timeIntervalSinceNow) <= 30 else {
            status = "No recent fix within 100 metres. Try again outdoors."
            cancel()
            return
        }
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
                status = "Allow notifications in iOS Settings to receive reminders."
                cancel()
                return
            }
            guard let grant = IOSMissionAutomations.shared.available.first(where: { $0.id == id }) else {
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
            cancel()
            do {
                try await center.add(request)
                if rules[id.uuidString]?.identifier != identifier { unschedule(identifier.uuidString) }
                else { status = "Reminder saved on this phone." }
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
                    }
                }
                if !places.rules.isEmpty {
                    IOSActionRow(title: "Remove all place reminders", tint: VaporTheme.err) { places.reset() }
                }
                if let status = places.status { Text(status).font(IOSType.caption).padding(14) }
            }
            .confirmationDialog("Set a reminder here?", isPresented: Binding(get: { selected != nil },
                set: { if !$0 { selected = nil } }), presenting: selected) { id in
                Button("When I arrive") { places.start(id, arrival: true) }
                Button("When I leave") { places.start(id, arrival: false) }
            }
            .onAppear { places.reconcile() }
            .onDisappear { places.cancel() }
        }
    }
}
