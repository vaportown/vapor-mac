// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest

/// A small, fast, seedable generator (SplitMix64), so a failing case replays from its seed.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    // Drawn here rather than by the standard library's `random(in:using:)`, whose method may
    // change between releases: a seed names the same case on every toolchain.
    mutating func int(_ range: ClosedRange<Int>) -> Int { Int(int64(Int64(range.lowerBound)...Int64(range.upperBound))) }
    mutating func int64(_ range: ClosedRange<Int64>) -> Int64 {
        let span = UInt64(bitPattern: range.upperBound &- range.lowerBound) &+ 1
        let offset = span == 0 ? next() : next().multipliedFullWidth(by: span).high
        return range.lowerBound &+ Int64(bitPattern: offset)
    }
    mutating func chance(_ probability: Double) -> Bool { Double(next() >> 11) * 0x1p-53 < probability }
    mutating func pick<T>(_ items: [T]) -> T { items[int(0...(items.count - 1))] }
}

extension XCTestCase {
    /// Runs `body` for `cases` seeds derived from `name`. On the first failing case it prints
    /// the seed and stops. Set `VAPOR_SPEECH_SEED` to run one seed again, or
    /// `VAPOR_SPEECH_CASES` to run more seeds than the default.
    func property(_ name: String, cases: Int = 100, file: StaticString = #filePath, line: UInt = #line,
                  _ body: (inout SeededGenerator) throws -> Void) rethrows {
        let base = name.utf8.reduce(UInt64(0xCBF2_9CE4_8422_2325)) { ($0 ^ UInt64($1)) &* 0x100_0000_01B3 }
        let seeds: [UInt64]
        if let text = ProcessInfo.processInfo.environment["VAPOR_SPEECH_SEED"], let seed = UInt64(text) {
            seeds = [seed]
        } else {
            let count = ProcessInfo.processInfo.environment["VAPOR_SPEECH_CASES"].flatMap(Int.init) ?? cases
            seeds = (0..<UInt64(max(1, count))).map { base &+ $0 }
        }
        for seed in seeds {
            let before = testRun?.failureCount ?? 0
            var generator = SeededGenerator(seed: seed)
            try body(&generator)
            if (testRun?.failureCount ?? 0) > before {
                let message = "property \(name) failed with seed \(seed); rerun with VAPOR_SPEECH_SEED=\(seed)"
                print(message)
                XCTFail(message, file: file, line: line)
                return
            }
        }
    }
}
