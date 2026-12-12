// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import SwiftUI
import VaporMacCore
import VaporUI

/// The read-only output of the installed host's `vapor host health --json`.
struct LocalSystemReading: Decodable {
    struct Space: Decodable {
        let totalBytes, availableBytes: UInt64
        let location: String?
    }
    struct Traffic: Decodable { let receiveBytesPerSecond, transmitBytesPerSecond: UInt64 }
    struct Power: Decodable {
        let externalPower: Bool?
        let batteryPercent: Int?
        let charging: Bool?
        let chargingMilliwatts: UInt64?
    }

    let version: Int
    let observedAtUnixMs: UInt64
    let intervalMs: UInt64
    let cpuBusyBasisPoints: Int?
    let memoryFreeBytes, memoryAvailableBytes, memoryTotalBytes: UInt64?
    let rootFilesystem, vaporDataFilesystem: Space?
    let network: Traffic?
    let power: Power
    let cpuTemperatureMillicelsius: Int?
    let thermalPressure: String?

    static let freshness: TimeInterval = 15
    var observedAt: Date { Date(timeIntervalSince1970: Double(observedAtUnixMs) / 1_000) }

    static func read(_ data: Data, at now: Date) throws -> Self {
        guard data.count <= 16_384 else { throw CocoaError(.fileReadCorruptFile) }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let sample = try decoder.decode(Self.self, from: data)
        let age = now.timeIntervalSince(sample.observedAt)
        guard sample.version == 1, (1...5_000).contains(sample.intervalMs),
              (-1..<Self.freshness).contains(age) else { throw CocoaError(.fileReadCorruptFile) }
        return sample
    }

    var rows: [VaporKeyValueRow] {
        let missing = "Unavailable"
        func bytes(_ count: UInt64) -> String {
            guard let value = Int64(exactly: count) else { return missing }
            return value.formatted(.byteCount(style: .file, spellsOutZero: false))
        }
        func capacity(_ free: UInt64?, total: UInt64?) -> String {
            guard let free, let total, total > 0, free <= total else { return missing }
            return "\(bytes(free)) of \(bytes(total))"
        }
        var powerParts: [String] = []
        if let external = power.externalPower { powerParts.append(external ? "Plugged in" : "On battery") }
        if let percent = power.batteryPercent, (0...100).contains(percent) { powerParts.append("\(percent)%") }
        if power.charging == true {
            if let mw = power.chargingMilliwatts {
                powerParts.append("Charging at " + (Double(mw) / 1_000).formatted(.number.precision(.fractionLength(0...1))) + " W")
            } else { powerParts.append("Charging") }
        }
        let cpu = cpuBusyBasisPoints.flatMap { (0...10_000).contains($0) ? Double($0) / 100 : nil }
        let pressure = thermalPressure.flatMap { ["nominal", "fair", "serious", "critical"].contains($0) ? $0.capitalized : nil }
        let degrees = cpuTemperatureMillicelsius.map { (Double($0) / 1_000).formatted(.number.precision(.fractionLength(0...1))) + " °C" }
        let thermal = [pressure, degrees].compactMap { $0 }.joined(separator: " · ")
        let memory = memoryAvailableBytes ?? memoryFreeBytes
        let dataDisk = vaporDataFilesystem
        let parentVolume = dataDisk?.location == "existing_ancestor"
        let knownLocation = parentVolume || dataDisk?.location == "existing_directory"
        return [
            .init(label: "Power", value: powerParts.isEmpty ? missing : powerParts.joined(separator: " · ")),
            .init(label: "CPU busy", value: cpu.map { $0.formatted(.number.precision(.fractionLength(0...1))) + "%" } ?? missing),
            .init(label: memoryAvailableBytes == nil ? "Memory free" : "Memory available", value: capacity(memory, total: memoryTotalBytes)),
            .init(label: "System disk available", value: capacity(rootFilesystem?.availableBytes, total: rootFilesystem?.totalBytes)),
            .init(label: parentVolume ? "Vapor parent volume available" : "Vapor disk available",
                  value: knownLocation ? capacity(dataDisk?.availableBytes, total: dataDisk?.totalBytes) : missing),
            .init(label: "Download", value: network.map { bytes($0.receiveBytesPerSecond) + "/s" } ?? missing),
            .init(label: "Upload", value: network.map { bytes($0.transmitBytesPerSecond) + "/s" } ?? missing),
            .init(label: "Thermal state", value: thermal.isEmpty ? missing : thermal)
        ]
    }
}

extension PoolStore {
    var offersLocalSystemReadings: Bool {
        guard usesManagedHostEndpoint else { return false }
        guard let selected = state.selectedHostId else { return true }
        guard case .connected(hasInitialSnapshot: true) = state.connection, !selected.isEmpty,
              daemonFeatures?.host == selected else { return false }
        return state.hosts.contains { $0.hostId == selected && $0.online }
    }
}

struct LocalSystemReadingsSection: View {
    let visible: Bool
    var refreshInterval: Duration = .seconds(5)
    var load: @MainActor () async throws -> Data = {
        try await CloudHostLinker.runInstalledCLI(arguments: ["host", "health", "--json"], input: Data(),
                                                  endpoint: .defaultLocal, timeout: .seconds(3))
    }
    @State private var expanded = false
    @State private var reading: LocalSystemReading?
    @State private var failed = false
    @State private var expired = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                expanded.toggle()
                expired = false
                reading = nil
                failed = false
            } label: {
                HStack {
                    Text("System readings").font(VaporFont.regular(14)).foregroundStyle(VaporTheme.ink)
                    Spacer()
                    VaporGlyphIcon(glyph: expanded ? .chevronDown : .chevronRight, size: 14)
                        .foregroundStyle(VaporTheme.inkMuted).accessibilityHidden(true)
                }
                .frame(minHeight: 32).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("vapor.settings.systemReadings")
            if expanded && visible {
                if let reading {
                    VaporSlotRenderer(node: .keyValueCard(title: "This Mac", rows: reading.rows))
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("vapor.settings.systemReadings.values")
                    Text("Measured \(reading.observedAt.formatted(date: .omitted, time: .standard))")
                        .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
                } else {
                    Text(failed ? "System readings unavailable." : (expired ? "Waiting for a fresh reading…" : "Reading this Mac…"))
                        .font(VaporFont.regular(12)).foregroundStyle(VaporTheme.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("vapor.settings.systemReadings.status")
                }
            }
        }
        .task(id: reading?.observedAt) {
            guard let captured = reading?.observedAt else { return }
            let remaining = max(0, captured.addingTimeInterval(LocalSystemReading.freshness).timeIntervalSinceNow)
            do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
            guard reading?.observedAt == captured else { return }
            reading = nil
            expired = true
        }
        .task(id: expanded && visible) {
            expired = false
            reading = nil
            failed = false
            guard expanded && visible else { return }
            while !Task.isCancelled {
                do {
                    let data = try await load()
                    try Task.checkCancellation()
                    reading = try LocalSystemReading.read(data, at: Date())
                    expired = false
                    failed = false
                } catch {
                    guard !Task.isCancelled else { return }
                    reading = nil
                    failed = true
                }
                do { try await Task.sleep(for: failed ? .seconds(30) : refreshInterval) }
                catch { return }
            }
        }
    }
}
