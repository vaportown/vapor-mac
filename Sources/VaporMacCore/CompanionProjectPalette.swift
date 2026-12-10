// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if canImport(CryptoKit)
import Foundation

/// Project assignments belong to this pairing and outlive the current session list.
public actor CompanionProjectPalette {
    public static let shared = CompanionProjectPalette()
    private let directory: URL
    private let name = "project-colours-v1"

    public init(directory: URL? = nil) {
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Vapor/ProjectColours", isDirectory: true)
    }

    private func file(_ mode: RelayConnectionMode) throws -> PairedDeviceCache {
        guard let file = PairedDeviceCache(mode: mode, directory: directory, domain: "town.vapor.project-colours.v1") else {
            throw VaporClientError.unauthorized
        }
        return file
    }

    public func slots(_ sightings: [ProjectPalette.Sighting], nowMs: Int64, mode: RelayConnectionMode) throws -> [String: Int] {
        try Task.checkCancellation()
        let file = try file(mode)
        var rows = try file.read([String: ProjectColour].self, name: name) ?? [:]
        guard rows.values.allSatisfy({ ProjectPalette.slots.contains($0.slot) }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if ProjectPalette.assign(&rows, sightings: sightings, nowMs: nowMs) {
            try Task.checkCancellation()
            try file.write(rows, name: name)
        }
        return rows.mapValues(\.slot)
    }

    public func eraseLocalData(for mode: RelayConnectionMode) throws {
        try file(mode).remove(name)
    }
}
#endif
