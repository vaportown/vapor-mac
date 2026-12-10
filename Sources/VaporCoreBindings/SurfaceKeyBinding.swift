// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CVaporAppCore
import Foundation

/// Resolve keyboard shortcuts using the same modal key map as the terminal client.
public enum SurfaceKeyBinding {
    public struct Action: Decodable {
        public let intent: String
        public let arg: String?
    }

    public static func resolve(key: String, mode: String, command: Bool) -> Action? {
        let stroke: [String: Any] = ["key": key, "mode": mode, "meta": command]
        guard let data = try? JSONSerialization.data(withJSONObject: stroke),
              let json = String(data: data, encoding: .utf8),
              let result = json.withCString({ vapor_core_resolve_key_json($0) }) else { return nil }
        defer { vapor_core_string_free(result) }
        return try? JSONDecoder().decode(Action.self, from: Data(String(cString: result).utf8))
    }
}
