// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// One receipt from a person-initiated batch on the local host.
public enum ComposerSearchPreparation: Equatable, Sendable {
    case embedded(Int), current, modelUnavailable, deferredPower, noIndex, changed

    public init(response: Data) throws {
        struct Receipt: Decodable { let status: String; let examined: Int?; let embedded: Int }
        guard response.count <= 4096 else { throw VaporClientError.invalidResponse }
        let receipt = try JSONDecoder().decode(Receipt.self, from: response)
        switch (receipt.status, receipt.embedded) {
        case ("ready", let count):
            guard let examined = receipt.examined, (1...8).contains(examined), (0...examined).contains(count)
            else { throw VaporClientError.invalidResponse }
            self = count == 0 ? .changed : .embedded(count)
        case ("current", 0): self = .current
        case ("model_unavailable", 0): self = .modelUnavailable
        case ("deferred_power", 0): self = .deferredPower
        case ("no_index", 0): self = .noIndex
        default: throw VaporClientError.invalidResponse
        }
    }
}
