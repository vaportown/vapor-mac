// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import ClefHalfPrecision
import XCTest

final class ClefHalfPrecisionTests: XCTestCase {
    func testBinary16StorageAndRounding() {
        let cases: [(Double, UInt16)] = [
            (0, 0x0000), (-0.0, 0x8000),
            (0x1p-25, 0), (0x1p-24, 1), (-0x1p-24, 0x8001),
            (0x1p-14, 0x0400), (1, 0x3c00), (-2, 0xc000), (65_504, 0x7bff),
            (1 + 0x1p-11, 0x3c00), (1 + 3 * 0x1p-11, 0x3c02),
            (.infinity, 0x7c00), (-.infinity, 0xfc00),
        ]
        for (value, bits) in cases { XCTAssertEqual(vapor_clef_encode_half(value), bits) }
        for bits in UInt16.min...UInt16.max {
            let decoded = vapor_clef_decode_half(bits)
            if bits & 0x7c00 == 0x7c00 && bits & 0x03ff != 0 {
                XCTAssertTrue(decoded.isNaN)
            } else {
                XCTAssertEqual(vapor_clef_encode_half(Double(decoded)), bits)
            }
        }
        XCTAssertTrue(vapor_clef_decode_half(vapor_clef_encode_half(.nan)).isNaN)
    }
}
