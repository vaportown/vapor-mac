// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporML

private extension NativeInference {
  // Try to take the slot in the same actor turn that releases it, before the waiter can run.
  func finishAndStartAnotherBatch() throws {
    finish()
    let available = canEmbedInBackground
    XCTAssertFalse(available)
    try beginBackgroundEmbedding()
  }
}

final class InferenceHandoffTests: XCTestCase, @unchecked Sendable {
  private func reserve(_ engine: NativeInference) async throws -> Task<Void, Error> {
    let request = Task { try await engine.beginForeground() }
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while !(await engine.foregroundWaiting) {
      guard ContinuousClock.now < deadline else {
        request.cancel()
        throw URLError(.timedOut)
      }
      await Task.yield()
    }
    return request
  }

  private func expectBusy(_ operation: () async throws -> Void) async throws {
    do {
      try await operation()
      XCTFail("Admitted overlapping requests")
    } catch ModelStoreError.unavailable(let reason) {
      XCTAssertEqual(reason, "GPU busy")
    }
  }

  func testForegroundOwnsTheNextSlotAndOtherForegroundRequestsFailWhileBusy() async throws {
    let engine = NativeInference()
    try await engine.beginBackgroundEmbedding()
    let foreground = try await reserve(engine)
    defer { foreground.cancel() }
    try await expectBusy { try await engine.beginForeground() }
    try await expectBusy { try await engine.finishAndStartAnotherBatch() }
    try await foreground.value
    try await expectBusy { try await engine.beginForeground() }
    try await expectBusy { try await engine.beginBackgroundEmbedding() }
    await engine.finish()
    try await engine.beginBackgroundEmbedding()
    await engine.finish()
  }

  func testTimeoutAndCancellationReleaseOnlyTheReservation() async throws {
    let engine = NativeInference()
    try await engine.beginBackgroundEmbedding()
    try await expectBusy { try await engine.beginForeground(timeout: .zero) }
    let cancelled = try await reserve(engine)
    cancelled.cancel()
    do {
      try await cancelled.value
      XCTFail("Cancelled request took the GPU")
    } catch is CancellationError {}
    try await expectBusy { try await engine.beginBackgroundEmbedding() }
    let retry = try await reserve(engine)
    await engine.finish()
    try await retry.value
    await engine.finish()
  }
}
