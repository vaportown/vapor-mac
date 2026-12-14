// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest

extension XCTestCase {
    func temporarySnapshotURL() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        // A failed control lookup stops rendering before a file exists.
        // Keep cleanup out of the error path so XCTest reports the missing control.
        addTeardownBlock {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
        return url
    }
}
