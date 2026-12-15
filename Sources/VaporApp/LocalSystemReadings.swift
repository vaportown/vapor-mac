// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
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
