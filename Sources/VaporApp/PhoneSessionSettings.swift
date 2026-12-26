// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporTabLink
import VaporUI

/// The listener belongs to the running app, independent of Settings navigation.
/// A launch or restart always begins with sharing off.
@MainActor private final class PhoneSharing: ObservableObject {
    static let shared = PhoneSharing()
    @Published private(set) var listener: PhoneSessions.Mac?
    @Published private(set) var message = ""
    @Published private(set) var starting = false

    private static func command(_ request: PhoneSessions.Request, host: String) async throws -> Data {
        try CloudHostLinker.requirePerson()
        let call = try request.command(host: host)
        return try await CloudHostLinker.runInstalledCLI(arguments: call.arguments, input: call.input, endpoint: .defaultLocal)
    }

    func start() async {
        guard !starting, listener == nil else { return }
        starting = true
        defer { starting = false }
        message = ""
        do {
            let data = try await Self.command(.snapshot(session: nil), host: "")
            let list = try JSONDecoder().decode(PhoneSessions.Board.self, from: data)
            guard list.matches(host: nil, row: nil) else { throw PhoneSessions.Failure.invalid }
            let host = list.host
            let mac = try PhoneSessions.Mac { request in
                let result = try await Self.command(request, host: host)
                return try request.response(result, host: host)
            }
            mac.onChange = { [weak self] in self?.objectWillChange.send() }
            mac.onStop = { [weak self] in
                self?.listener = nil
                self?.message = "Sharing ended. Pair again to reconnect."
            }
            listener = mac
        } catch {
            message = "Couldn’t open sessions. Update the Vapor CLI and local daemon, then open Vapor outside a session."
        }
    }
}

struct PhoneSessionSettings: View {
    @ObservedObject private var sharing = PhoneSharing.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Sessions on iPhone").font(VaporFont.bold(13))
            Text("A paired iPhone on this network can read and reply to every open session on this Mac, including sessions you start later. It can read accepted session views and the mission view in a mission chat. Access ends after eight hours or when you stop sharing or quit Vapor.")
                .font(VaporFont.reading(13))
                .fixedSize(horizontal: false, vertical: true)
            if let mac = sharing.listener {
                if mac.connected {
                    Text("Sharing with one iPhone").foregroundStyle(VaporTheme.ok)
                } else if let number = mac.number {
                    Text("Allow access only if this code matches your iPhone.")
                    Text(number).font(VaporFont.bold(22)).textSelection(.disabled)
                    Button("Allow this iPhone") { mac.accept() }
                        .buttonStyle(VaporActionButtonStyle(variant: .accent, compact: true))
                } else if let code = mac.code, let image = questionCodeImage(code) {
                    Text("In Vapor on iPhone, open Nearby sessions and scan this code within three minutes.")
                        .fixedSize(horizontal: false, vertical: true)
                    Image(decorative: image, scale: 1)
                        .interpolation(.none).resizable().frame(width: 196, height: 196)
                        .padding(18).background(.white).privacySensitive()
                }
                Button(mac.connected ? "Stop sharing" : "Cancel pairing") { mac.close() }
                    .buttonStyle(VaporActionButtonStyle(variant: .destructive, compact: true))
            } else {
                Button(sharing.starting ? "Checking sessions…" : "Pair iPhone") {
                    Task { await sharing.start() }
                }
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                .disabled(sharing.starting)
                if !sharing.message.isEmpty {
                    Text(sharing.message).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityIdentifier("vapor.settings.phoneSessions")
        .font(VaporFont.reading(13))
    }
}
