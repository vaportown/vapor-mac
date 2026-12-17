// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import SwiftUI
import VaporMacCore
import VaporUI

extension SnapshotRenderer {
    static func renderSessionPhone(in folder: URL) throws -> [String] {
        let devices = Data(#"{"ok":true,"devices":[{"id":"mac","name":"Studio","kind":"mac","hostId":"studio"},{"id":"phone","name":"Test phone","kind":"ios"}]}"#.utf8)
        let phones = try QuestionPhone.candidates(devices, host: "studio")
        let view = "g-" + String(repeating: "1", count: 32)
        let row = "r-" + String(repeating: "2", count: 32)
        let grant = "i-" + String(repeating: "3", count: 32)
        let link: [String: Any] = ["view_id": view, "row_id": row, "device_id": "phone", "has_other_rows": false]
        let locator: [String: Any] = [
            "version": 1, "issuer": "https://vapor.town", "audience": "vapor.sessions.input.v1",
            "host_id": "studio", "device_id": "phone", "grant_id": grant, "view_id": view, "row_id": row,
        ]
        let preview: [String: Any] = ["locator": locator, "actions": ["queue"],
                                      "expires_at": Int(Date().timeIntervalSince1970) + 300]
        var prepared = false
        var approvals = 0
        let access = SessionPhoneAccess(
            subject: .init(hostID: "studio", taskID: "build", createdAtSecs: 123, sessionID: "wrapper"),
            project: "books", title: "Build the index", current: { true }, phones: { phones }, run: { command, data in
                let args = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                switch command {
                case .selection:
                    var value: [String: Any] = ["views": [link], "actions": []]
                    if args?["device_id"] as? String == "phone" {
                        value["actions"] = ["reply", "queue", "steer"]
                        value["view_id"] = view
                        value["row_id"] = row
                    }
                    if prepared { value["current"] = preview.merging(["approved": approvals == 1]) { _, b in b } }
                    return try JSONSerialization.data(withJSONObject: value)
                case .prepare:
                    guard args?["actions"] as? [String] == ["queue"] else { throw CocoaError(.fileReadCorruptFile) }
                    prepared = true
                    return try JSONSerialization.data(withJSONObject: preview)
                case .approve:
                    approvals += 1
                    throw URLError(.timedOut)
                default: throw CocoaError(.userCancelled)
                }
            })
        let review = folder.appendingPathComponent("session-phone-review.png")
        let recovered = folder.appendingPathComponent("session-phone-recovered.png")
        let size = NSSize(width: 320, height: 330)
        let content = SessionPhonePanel(service: access).padding(12)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(VaporTheme.panelBg).environment(\.accessibilityEnabled, true).environment(\.scenePhase, .active)
        try renderPNG(view: content, to: recovered, size: size) { host in
            @MainActor func press(_ suffix: String) throws {
                let button = try element(in: host, id: "vapor.session.phone" + suffix, enabled: true, timeout: .seconds(5))
                guard button.accessibilityPerformPress?() == true else { throw CocoaError(.userCancelled) }
            }
            try press("")
            try press(".device.phone")
            try press(".queue")
            try press(".review")
            _ = try element(in: host, id: "vapor.session.phone.confirm", enabled: true, timeout: .seconds(5))
            guard prepared, approvals == 0 else { throw CocoaError(.fileReadCorruptFile) }
            try writePNG(host, to: review, size: size)
            try press(".confirm")
            try press(".check")
            _ = try element(in: host, id: "vapor.session.phone.revoke", enabled: true, timeout: .seconds(5))
            guard approvals == 1 else { throw CocoaError(.fileReadCorruptFile) }
        }
        return [review.path, recovered.path]
    }
}
#endif
