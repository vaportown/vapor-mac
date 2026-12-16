// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// Page-supplied hints, nearest component first. Never carry a directory,
/// URL, property value, or raw debug stack across the review boundary.
public struct BrowserReactContext: Codable, Equatable, Sendable {
    public let components: [String]
    public let source: String?

    package static let maxFrames = 5
    package static let maxDescription = 112

    public var description: String {
        let names = components.joined(separator: " ← ")
        return "React · " + names + (source.map { " · " + $0 } ?? "")
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        var items = try fields.nestedUnkeyedContainer(forKey: .components)
        var names: [String] = []
        while !items.isAtEnd {
            guard names.count < Self.maxFrames else { throw Self.invalid }
            let name = try items.decode(String.self)
            guard (2...48).contains(name.utf8.count),
                  name.wholeMatch(of: /[A-Z][A-Za-z0-9_]*/) != nil else { throw Self.invalid }
            names.append(name)
        }
        guard !names.isEmpty else { throw Self.invalid }
        components = names
        source = try fields.decodeIfPresent(String.self, forKey: .source)
        if let source {
            guard source.utf8.count <= 64,
                  source.wholeMatch(of: /[A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]+)*\.(?:[jt]sx?|[cm]js):[1-9][0-9]{0,6}(?::[1-9][0-9]{0,6})?/) != nil
            else { throw Self.invalid }
        }
        guard description.count <= Self.maxDescription else { throw Self.invalid }
    }

    private static var invalid: DecodingError {
        .dataCorrupted(.init(codingPath: [], debugDescription: "Invalid React component description."))
    }
}
