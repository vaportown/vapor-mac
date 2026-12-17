// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// A name is only a label. A selection and the subsequent review always use
/// the device ID. A missing or ambiguous device list cannot grant an answer.
public struct QuestionPhone: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String

    public static func candidates(_ data: Data, host: String) throws -> [Self] {
        struct Devices: Decodable {
            struct Entry: Decodable {
                let id: String
                let name: String
                let kind: String
                let hostId: String?
            }
            let ok: Bool
            let devices: [Entry]
        }
        let page = try JSONDecoder().decode(Devices.self, from: data)
        let devices = page.devices
        guard page.ok, !host.isEmpty,
              devices.contains(where: { $0.hostId?.utf8.elementsEqual(host.utf8) == true && $0.kind == "mac" }),
              Set(devices.map(\.id)).count == devices.count else { return [] }
        return devices.compactMap { device in
            guard device.kind == "ios", device.hostId == nil,
                  (1...128).contains(device.id.utf8.count),
                  device.id.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                      (48...57).contains($0) || $0 == 45 || $0 == 95 }) else { return nil }
            let name = device.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let readable = !name.isEmpty && name.rangeOfCharacter(from: .controlCharacters) == nil
            return Self(id: device.id, name: readable ? String(name.prefix(80)) : "iPhone")
        }
    }
}

#if os(macOS) || os(iOS)
extension VaporClient {
    public func questionPhones(token: String, host: String, decision: Bool = false, selected: String? = nil) async throws -> [QuestionPhone] {
        try await pairedPhones(token: token, host: host, input: false, decision: decision, selected: selected)
    }

    public func sessionInputPhones(token: String, host: String) async throws -> [QuestionPhone] {
        try await pairedPhones(token: token, host: host, input: true)
    }

    private func pairedPhones(token: String, host: String, input: Bool, decision: Bool = false, selected: String? = nil) async throws -> [QuestionPhone] {
        guard !token.isEmpty, cloudBaseURL == RelayConnectionMode.defaultCloudBaseURL else { return [] }
        let request = try buildCloudRequest(method: "GET", path: "/api/devices", bearerToken: token)
        let phones = try QuestionPhone.candidates(await executeRaw(request, responseLimit: 256 * 1024), host: host)
        let candidates = phones.filter { selected == nil || $0.id == selected }
        guard let first = candidates.first else { return [] }
        // This is a read-only availability check. An older or disabled
        // service must leave the ordinary local answer sheet unchanged.
        let path = input ? "/api/relay/v2/paired-session-input/recipient" : "/api/relay/v2/paired-notifications/recipient"
        var check = try buildCloudRequest(method: "GET", path: path,
                                          bearerToken: token)
        guard let base = check.url, var url = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return [] }
        url.queryItems = [URLQueryItem(name: "host_id", value: host), URLQueryItem(name: "device_id", value: first.id)]
        if decision { url.queryItems?.append(URLQueryItem(name: "decisions", value: "once")) }
        guard let destination = url.url else { return [] }
        check.url = destination
        let pair = try JSONSerialization.jsonObject(with: await executeRaw(check, responseLimit: 4096)) as? [String: String]
        guard pair?["host_id"]?.utf8.elementsEqual(host.utf8) == true, pair?["device_id"] == first.id,
              pair?["issuer"] == "https://vapor.town",
              pair?["audience"] == (input ? "vapor.sessions.input.v1" : "vapor.notifications.answer.paired.v1")
        else { return [] }
        return candidates
    }
}
#endif
