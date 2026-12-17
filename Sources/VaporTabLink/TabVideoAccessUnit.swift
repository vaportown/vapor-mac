// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if compiler(>=6.2) && canImport(VideoToolbox)
import Foundation

/// One picture from the peer's H.264 channel. Browser sends four-byte Annex B
/// start codes, one SPS and PPS before each IDR, and no sets on delta pictures.
/// Reject malformed boundaries before handing compressed data to VideoToolbox.
struct TabVideoAccessUnit {
    let parameters: (sps: Data, pps: Data)?
    let sample: Data

    init(_ bytes: Data) throws {
        guard (6...2_097_152).contains(bytes.count), bytes.starts(with: [0, 0, 0, 1]) else {
            throw TabLinkError.invalid
        }
        var start = bytes.startIndex + 4
        let marker = Data([0, 0, 1])
        var sps: Data?
        var pps: Data?
        var picture = false
        var index = 0
        var sample = Data()
        sample.reserveCapacity(bytes.count)
        while true {
            let next = bytes.range(of: marker, in: start..<bytes.endIndex)
            let end: Int
            if let next {
                guard next.lowerBound > start, bytes[next.lowerBound - 1] == 0 else { throw TabLinkError.invalid }
                end = next.lowerBound - 1
            } else {
                end = bytes.endIndex
            }
            let size = end - start
            guard index < 512, size >= 2, bytes[start] & 0x80 == 0 else { throw TabLinkError.invalid }
            let kind = bytes[start] & 31
            switch kind {
            case 7:
                guard index == 0, (4...65_535).contains(size) else { throw TabLinkError.invalid }
                sps = bytes.subdata(in: start..<end)
            case 8:
                guard index == 1, sps != nil, size <= 65_535 else { throw TabLinkError.invalid }
                pps = bytes.subdata(in: start..<end)
            case 1, 5, 6:
                if kind != 6 {
                    guard (kind == 5) == (pps != nil) else { throw TabLinkError.invalid }
                    picture = true
                }
                withUnsafeBytes(of: UInt32(size).bigEndian) { sample.append(contentsOf: $0) }
                sample.append(bytes[start..<end])
            default:
                throw TabLinkError.invalid
            }
            guard let next else { break }
            start = next.upperBound
            index += 1
        }
        guard picture, (sps == nil) == (pps == nil) else { throw TabLinkError.invalid }
        parameters = sps.flatMap { sequence in pps.map { (sequence, $0) } }
        self.sample = sample
    }
}
#endif
