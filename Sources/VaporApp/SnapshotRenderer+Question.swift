// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import SwiftUI
import VaporMacCore
import VaporUI

extension SnapshotRenderer {
    static func renderQuestionSharing(in folder: URL) throws -> [String] {
        let row = Data(#"{"id":"ntf_demo","session_id":"build","title":"When should I run the tests?","updated":"2026-12-17T09:00:00.000Z"}"#.utf8)
        let item = try JSONDecoder().decode(NotificationFormList.Item.self, from: row)
        let form = #"""
        {"id":"ntf_demo","session_id":"build","title":"When should I run the tests?","state":"open",
         "updated":"2026-12-17T09:00:00.000Z","request":{"answer_path":"mailbox",
         "answer":{"kind":"choice","options":["Now","After the build"]},
         "actions":[{"id":"choose","label":"Choose","surfaces":["ios"]}]}}
        """#
        let record = try JSONDecoder().decode(NotificationFormRecord.self, from: Data(form.utf8))
        let access = NotificationFormAccess(host: "studio", mountID: "demo", surface: "mac", receiptKey: { _ in "" },
            show: { _ in record }, answer: { _, _ in throw CocoaError(.userCancelled) })
        let grant = "n-" + String(repeating: "c", count: 32)
        let locator = #"{"version":1,"issuer":"https://vapor.town","audience":"vapor.notifications.answer.paired.v1","notification_id":"ntf_demo","seen_updated":"2026-12-17T09:00:00.000Z","host_id":"studio","device_id":"iphone","grant_id":"\#(grant)"}"#
        let devices = Data(#"{"ok":true,"devices":[{"kind":"mac","hostId":"studio","id":"desk","name":"Studio"},{"id":"iphone","kind":"ios","name":"Test phone"}]}"#.utf8)
        var calls: [String] = []
        let sharing = QuestionSharing(item: item, access: access, phones: { _ in
            try QuestionPhone.candidates(devices, host: "studio")
        }, run: { operation, _ in
            calls.append(operation)
            switch operation {
            case "grants" where !calls.contains("approve"):
                return Data(#"{"host_id":"studio","grants":[]}"#.utf8)
            case "prepare":
                return Data(#"{"locator":\#(locator),"form":\#(form)}"#.utf8)
            case "approve":
                throw URLError(.timedOut)
            case "grants":
                return Data(#"{"host_id":"studio","grants":[{"grant_id":"\#(grant)","notification_id":"ntf_demo","state":"active","device_id":"iphone"}]}"#.utf8)
            default:
                throw CocoaError(.userCancelled)
            }
        })
        let size = NSSize(width: 320, height: 460)
        let review = folder.appendingPathComponent("question-phone-review.png")
        let recovery = folder.appendingPathComponent("question-phone-recovery.png")
        let view = ShareQuestion(sharing: sharing).frame(width: size.width, height: size.height)
            .background(VaporTheme.panelBg).environment(\.accessibilityEnabled, true).environment(\.scenePhase, .active)
        try renderPNG(view: view, to: recovery, size: size) { host in
            @MainActor func press(_ id: String) throws {
                let button = try element(in: host, id: "vapor.question." + id, enabled: true, timeout: .seconds(5))
                guard button.accessibilityPerformPress?() == true else { throw CocoaError(.userCancelled) }
            }
            try press("share")
            try press("phone.iphone")
            _ = try element(in: host, text: item.title, inScroll: true)
            _ = try element(in: host, id: "vapor.question.allow", enabled: true)
            guard calls == ["grants", "grants", "prepare"] else { throw CocoaError(.fileReadCorruptFile) }
            try writePNG(host, to: review, size: size)
            try press("allow")
            try press("check")
            _ = try element(in: host, text: "Shared with iPhone", inScroll: true)
            guard calls == ["grants", "grants", "prepare", "approve", "grants"] else { throw CocoaError(.fileReadCorruptFile) }
        }
        return [review.path, recovery.path]
    }
}
#endif
