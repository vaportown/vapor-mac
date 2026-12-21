// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import os
import QuartzCore
import SwiftUI
import VaporMacCore
import XCTest
@testable import VaporApp

struct ScrollCadence {
    let hz: Int

    init?(maximum: Int) {
        guard maximum > 0 else { return nil }
        hz = min(maximum, 120)
    }

    static let headlineUpdates = 16
    var framesPerPass: Int { max(2 * hz, Self.headlineUpdates) }
    var total: Int { 3 * framesPerPass }
    var step: CGFloat { 1_920 / CGFloat(framesPerPass) }
    var lateThresholdMs: Double { 1500 / Double(hz) }

    func stats(_ samples: [Double]) -> [String: Any] {
        let sorted = samples.sorted()
        func percentile(_ q: Double) -> Double {
            sorted.isEmpty ? 0 : sorted[Int(Double(sorted.count - 1) * q)]
        }
        return [
            "callbackIntervals": samples.count,
            "medianCallbackMs": percentile(0.5),
            "p95CallbackMs": percentile(0.95),
            "p99CallbackMs": percentile(0.99),
            "intervalsOverOneAndHalfFrames": samples.filter { $0 > lateThresholdMs }.count,
        ]
    }
}

/// Keep the first traversal. A late display callback can also mean the
/// main thread was waiting, so record its CPU time over the same interval.
struct ScrollTimings {
    private var previous: (time: CFTimeInterval, cpu: UInt64)?
    private(set) var intervals = [Double]()
    private(set) var mainThreadMs = [Double]()

    mutating func sample(at time: CFTimeInterval, cpu: UInt64) {
        if let previous {
            intervals.append((time - previous.time) * 1_000)
            mainThreadMs.append((Double(cpu) - Double(previous.cpu)) / 1_000_000)
        }
        previous = (time, cpu)
    }
}

/// A callback can start late, or spend its remaining time doing the
/// synchronous move. Neither tells us when the compositor presented it.
struct ScrollTargets {
    private var lead = [Double]()
    private var cost = [Double]()
    private let log = OSSignposter(subsystem: "town.vapor.mac", category: "ScrollTests")

    struct Move {
        let index: Int
        let start: CFTimeInterval
        let signpost: OSSignpostIntervalState?
    }

    init(count: Int) {
        lead.reserveCapacity(count)
        cost.reserveCapacity(count)
    }

    mutating func begin(at start: CFTimeInterval, target: CFTimeInterval) -> Move {
        let index = lead.count
        lead.append((target - start) * 1_000)
        // An unfinished move must fail the JSON check, never produce a fast sample.
        cost.append(.nan)
        let state = log.isEnabled ? log.beginInterval("Scroll move", id: log.makeSignpostID()) : nil
        return Move(index: index, start: start, signpost: state)
    }

    mutating func finish(_ move: Move, at end: CFTimeInterval) {
        cost[move.index] = (end - move.start) * 1_000
        if let state = move.signpost { log.endInterval("Scroll move", state) }
    }

    func add(to receipt: inout [String: Any]) {
        receipt["targetLeadMs"] = lead
        receipt["moveCostMs"] = cost
    }
}

/// Advance after timing the previous move. Both downward passes visit the same
/// positions, with an unmodified return trip between them.
private struct ScrollRun {
    let cadence: ScrollCadence
    private(set) var timings = ScrollTimings()
    var intervals: [Double] { timings.intervals }

    init(cadence: ScrollCadence) { self.cadence = cadence }

    mutating func advance(at time: CFTimeInterval, cpu: UInt64 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) -> (y: CGFloat, update: Bool)? {
        guard intervals.count < cadence.total else { return nil }
        timings.sample(at: time, cpu: cpu)
        guard intervals.count < cadence.total else { return nil }
        let n = cadence.framesPerPass
        let pass = intervals.count / n
        let step = intervals.count % n + 1
        let position = pass == 1 ? n - step : step
        // Distribute the remainder across frames when the rate isn't a multiple of eight.
        let updates = ScrollCadence.headlineUpdates
        let change = pass == 2 && step * updates / n != (step - 1) * updates / n
        return (CGFloat(position) * cadence.step, change)
    }
}

/// The compact list has one fixed-height column. The remaining document
/// height bounds the header and footer together. Require the entire row to
/// fit for either extreme, without walking the accessibility tree mid-scroll.
private func visibleRow(in clip: CGRect, documentHeight: CGFloat, count: Int) -> Int? {
    let height = CGFloat(GridDensity.list.cellHeight)
    let gap = CGFloat(GridDensity.gap)
    let stride = height + gap
    let extra = documentHeight - (CGFloat(count) * stride - gap)
    guard count > 0, !clip.isEmpty, clip.minY >= 0, clip.maxY <= documentHeight,
          documentHeight.isFinite, extra >= 0, extra + height <= clip.height else { return nil }
    let index = Int((clip.midY - extra / 2) / stride)
    let top = CGFloat(index) * stride
    guard (0..<count).contains(index), clip.minY <= top, top + extra + height <= clip.maxY else { return nil }
    return index
}

private struct AppKitWork {
    var nextEventMs = 0.0
    var sendEventMs = 0.0
    var updateWindowsMs = 0.0
    var wallMs = 0.0
    var calls = 0
    var acrossMoves = 0

    typealias Stamp = (cpu: UInt64, wall: Double)

    mutating func add(_ field: WritableKeyPath<Self, Double>, from start: Stamp, to end: Stamp) {
        guard end.cpu >= start.cpu, end.wall >= start.wall else { return }
        self[keyPath: field] += Double(end.cpu - start.cpu) / 1_000_000
        wallMs += (end.wall - start.wall) * 1_000
        calls += 1
    }
}

#if DEBUG
/// The display link can fire inside an AppKit call. Split the run loop
/// timeline at the same instants as the display samples, independently of
/// whether the enclosing call has returned.
@MainActor
private final class ScrollRunLoop {
    private enum Phase { case awake, observers, waiting }
    typealias Stamp = AppKitWork.Stamp
    private struct Interval {
        var observerMs = 0.0, observerCPU = 0.0
        var waitMs = 0.0, waitCPU = 0.0
    }

    private var previous: Stamp?
    private var phase = Phase.awake
    private var enclosing: [Phase] = []
    private var interval = Interval()
    private var samples: [Interval] = []

    private var observers: [CFRunLoopObserver] = []

    func start() {
        precondition(observers.isEmpty)
        let before = CFRunLoopActivity.beforeWaiting.rawValue
        let wake = CFRunLoopActivity.afterWaiting.rawValue
        let boundary = CFRunLoopActivity.entry.rawValue | CFRunLoopActivity.exit.rawValue
        func observer(_ mask: CFOptionFlags, order: CFIndex) -> CFRunLoopObserver {
            CFRunLoopObserverCreateWithHandler(nil, mask, true, order) { [weak self] _, activity in
                MainActor.assumeIsolated {
                    let stamp = (clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID), CACurrentMediaTime())
                    self?.record(activity, late: order > 0, at: stamp)
                }
            }
        }
        // Bracket other before-wait observers. Timing the entire span
        // through wake-up as sleep would include their main-thread work.
        observers = [observer(before | wake | boundary, order: -100_000_000),
                     observer(before, order: 100_000_000)]
        for observer in observers { CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes) }
    }

    func stop() {
        for observer in observers { CFRunLoopObserverInvalidate(observer) }
        observers.removeAll()
        enclosing.removeAll()
        phase = .awake
        previous = nil
    }

    func record(_ activity: CFRunLoopActivity, late: Bool = false, at stamp: Stamp) {
        // An observer can run another loop. Count the nested loop once,
        // then resume the outer phase, even if a display tick intervened.
        switch activity {
        case .entry:
            enclosing.append(phase)
            mark(.awake, at: stamp)
        case .exit:
            mark(enclosing.popLast() ?? .awake, at: stamp)
        case .beforeWaiting:
            mark(late ? .waiting : .observers, at: stamp)
        default:
            mark(.awake, at: stamp)
        }
    }

    private func mark(_ next: Phase, at stamp: Stamp) {
        defer { phase = next }
        guard let previous else { return }
        self.previous = stamp
        let cpu = (Double(stamp.cpu) - Double(previous.cpu)) / 1_000_000
        let wall = (stamp.wall - previous.wall) * 1_000
        switch phase {
        case .awake: break
        case .observers:
            interval.observerMs += wall
            interval.observerCPU += cpu
        case .waiting:
            interval.waitMs += wall
            interval.waitCPU += cpu
        }
    }

    func tick(at stamp: Stamp) {
        if previous != nil {
            mark(phase, at: stamp)
            samples.append(interval)
            interval = Interval()
        }
        previous = stamp
    }

    func report() -> [String: [Double]] {
        ["observerMs": samples.map(\.observerMs), "observerCPU": samples.map(\.observerCPU),
         "waitMs": samples.map(\.waitMs), "waitCPU": samples.map(\.waitCPU)]
    }
}

/// Keep the first traversal separate from the later edit trials. A move can
/// return before SwiftUI paints. Leave its counters attached until the next
/// callback, including the one that starts the return trip.
@MainActor
private final class FirstScrollWork {
    let loop = ScrollRunLoop()
    private let steps: [SessionGridMeasurement]
    private var appKit: [AppKitWork]
    private var overlap: [AppKitWork]
    private var activeCall: WritableKeyPath<AppKitWork, Double>?
    private var partStart: AppKitWork.Stamp?
    private var current: Int?
    private var moveMs: [Double] = []
    private var complete = false

    init(frames: Int) {
        steps = (0..<frames).map { _ in SessionGridMeasurement() }
        appKit = Array(repeating: AppKitWork(), count: frames)
        overlap = Array(repeating: AppKitWork(), count: frames)
        moveMs.reserveCapacity(frames)
    }

    func begin(_ index: Int, at stamp: AppKitWork.Stamp? = nil) -> Bool {
        // The previous interval ends here, even on the first return move.
        if let current, let field = activeCall, let partStart, let stamp {
            overlap[current].add(field, from: partStart, to: stamp)
        }
        partStart = nil
        guard steps.indices.contains(index), index == moveMs.count else {
            SessionGridMeasurement.active = nil
            current = nil
            complete = index == steps.count && moveMs.count == steps.count
            return false
        }
        current = index
        SessionGridMeasurement.active = steps[index]
        return true
    }

    func moved(from start: UInt64, to end: UInt64) {
        guard end >= start else { return }
        moveMs.append(Double(end - start) / 1_000_000)
    }

    nonisolated private static func sample() -> AppKitWork.Stamp {
        (clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID), CACurrentMediaTime())
    }

    // Resume timing the event only after the nested display callback finishes.
    func returned(at stamp: AppKitWork.Stamp? = nil) {
        if activeCall != nil, current != nil { partStart = stamp ?? Self.sample() }
    }

    // Preserve whole-call totals. Split an overlapping call at every callback
    // and keep its parts separate so a move never counts as event handling.
    func event<T>(_ field: WritableKeyPath<AppKitWork, Double>,
                  stamp: () -> AppKitWork.Stamp = { FirstScrollWork.sample() },
                  _ perform: () -> T) -> T {
        guard !complete, activeCall == nil else { return perform() }
        // A call begun during warmup can also deliver the first measured
        // move. Its first timed segment starts when that move returns.
        let index = current
        activeCall = field
        partStart = index == nil ? nil : stamp()
        let result = perform()
        let end = index == nil && partStart == nil ? nil : stamp()
        if current != index {
            if let index { appKit[index].acrossMoves += 1 }
            if let current, let partStart, let end {
                overlap[current].add(field, from: partStart, to: end)
            }
        } else if let index, let partStart, let end {
            appKit[index].add(field, from: partStart, to: end)
        }
        activeCall = nil
        partStart = nil
        return result
    }

    func report() -> [String: Any]? {
        guard complete else { return nil }
        return ["nextEventMs": appKit.map(\.nextEventMs), "sendEventMs": appKit.map(\.sendEventMs),
                "updateWindowsMs": appKit.map(\.updateWindowsMs), "eventWallMs": appKit.map(\.wallMs),
                "eventCalls": appKit.map(\.calls), "eventsAcrossMoves": appKit.map(\.acrossMoves),
                "overlapParts": overlap.map(\.calls), "overlapWallMs": overlap.map(\.wallMs),
                "overlapNextEventMs": overlap.map(\.nextEventMs), "overlapSendEventMs": overlap.map(\.sendEventMs),
                "overlapUpdateWindowsMs": overlap.map(\.updateWindowsMs),
                "moveMs": moveMs, "rebinds": steps.map(\.rebinds), "cellBodies": steps.map(\.cellBodies),
                "mappedFrames": steps.map(\.mappedFrames), "placements": steps.map(\.placements),
                "avatarMounts": steps.map(\.avatarMounts), "composerBodies": steps.map(\.composerBodies),
                "mapControlsBodies": steps.map(\.mapControlsBodies), "harnessStatusBodies": steps.map(\.harnessStatusBodies)]
    }
}

/// Index work by the move that caused it, including the last one. Only the
/// display-link callback consumes counters. Exclude the warmup and stop at n.
@MainActor
private final class ScrollTrace {
    let work = SessionGridMeasurement()
    var valid = true
    let edits: Set<Int>
    private let frames: Int
    private let shift: Int
    private var last: UInt64?
    private var cpuMs: [Double] = []
    private var rebinds: [Int] = []
    private var bodies: [Int] = []
    private var editedBodies: [Int] = []

    init(frames: Int, shift: Int) {
        self.frames = frames
        self.shift = shift
        let count = ScrollCadence.headlineUpdates
        // Leave the last edit and its successor in range in both passes.
        edits = Set((1...count).map { min((frames * $0 - 1) / count, frames - 3) + shift })
        cpuMs.reserveCapacity(frames)
        rebinds.reserveCapacity(frames)
        bodies.reserveCapacity(frames)
        editedBodies.reserveCapacity(frames)
    }

    func matchedRow(at tick: Int, in clip: CGRect, documentHeight: CGFloat, count: Int) -> Int? {
        // Use the intersection of the two requested positions. Allow one
        // point of scroll rounding and verify against the actual viewport.
        let delta = 1_920 / CGFloat(frames)
        let start = CGFloat(tick + 1 - shift) * delta
        let shared = CGRect(x: clip.minX, y: start + delta + 1, width: clip.width, height: clip.height - delta - 2)
        guard clip.contains(shared) else { return nil }
        return visibleRow(in: shared, documentHeight: documentHeight, count: count)
    }

    func sample(cpu: UInt64) -> Bool {
        guard cpuMs.count < frames else { return false }
        if let last {
            guard cpu >= last else { valid = false; return false }
            cpuMs.append(Double(cpu - last) / 1_000_000)
            rebinds.append(work.rebinds)
            bodies.append(work.cellBodies)
            editedBodies.append(work.lastEditedBodies)
        }
        last = cpu
        work.rebinds = 0
        work.cellBodies = 0
        work.lastEditedBodies = 0
        return cpuMs.count < frames
    }

    func report(intervals: [Double], edits: [Int], rows: [Int]) -> [String: Any]? {
        guard valid, cpuMs.count == frames, intervals.count == frames, edits == self.edits.sorted(),
              rows.count == edits.count, Set(rows).count == ScrollCadence.headlineUpdates,
              cpuMs.contains(where: { $0 > 0 }) else { return nil }
        return ["callbackMs": intervals, "mainThreadMs": cpuMs, "rebinds": rebinds,
                "cellBodies": bodies, "lastEditedBodies": editedBodies, "editIndices": edits, "rowIndices": rows]
    }
}
#endif

@MainActor
final class DisplayScrollTests: XCTestCase {
    func testScrollTargetsKeepNegativeLeadAndPairEachReturnWithItsMove() throws {
        var targets = ScrollTargets(count: 2)
        let first = targets.begin(at: 1, target: 1.005)
        let late = targets.begin(at: 1.002, target: 1.001)
        targets.finish(late, at: 1.003)
        var result = [String: Any]()
        targets.add(to: &result)
        XCTAssertFalse(JSONSerialization.isValidJSONObject(result))
        targets.finish(first, at: 1.008)
        targets.add(to: &result)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(result))
        let lead = try XCTUnwrap(result["targetLeadMs"] as? [Double])
        let cost = try XCTUnwrap(result["moveCostMs"] as? [Double])
        XCTAssertEqual(lead.count, 2)
        XCTAssertEqual(cost.count, 2)
        XCTAssertEqual(lead[0], 5, accuracy: 0.0001)
        XCTAssertEqual(cost[0], 8, accuracy: 0.0001)
        XCTAssertEqual(lead[1], -1, accuracy: 0.0001)
        XCTAssertEqual(cost[1], 1, accuracy: 0.0001)
    }

    func testScrollSamplingAdaptsToTheDisplayAndKeepsTheSameTravel() throws {
        XCTAssertNil(ScrollCadence(maximum: 0))
        for hz in [60, 90, 120, 144] {
            let cadence = try XCTUnwrap(ScrollCadence(maximum: hz))
            XCTAssertEqual(cadence.hz, min(hz, 120))
            XCTAssertEqual(cadence.framesPerPass, 2 * cadence.hz)
            XCTAssertEqual(CGFloat(cadence.framesPerPass) * cadence.step, 1920, accuracy: 0.01)
            XCTAssertEqual(cadence.lateThresholdMs, 1500 / Double(cadence.hz), accuracy: 0.001)
            let frame = 1000 / Double(cadence.hz)
            let sample = cadence.stats([frame, frame * 2, frame])
            XCTAssertEqual(sample["intervalsOverOneAndHalfFrames"] as? Int, 1)
            XCTAssertEqual(cadence.stats([])["callbackIntervals"] as? Int, 0)
        }
    }

    func testEachScrollMoveGetsOneIntervalAndEachPassCoversTheSameRows() throws {
        for hz in [60, 90, 120, 144] {
            let cadence = try XCTUnwrap(ScrollCadence(maximum: hz))
            var run = ScrollRun(cadence: cadence)
            let n = cadence.framesPerPass
            var positions: [CGFloat] = []
            var updates: [Int] = []
            for index in 0..<(3 * n) {
                let move = try XCTUnwrap(run.advance(at: Double(index), cpu: UInt64(index) * 2_000_000))
                XCTAssertEqual(run.intervals.count, index)
                positions.append(move.y)
                if move.update { updates.append(index) }
            }
            XCTAssertNil(run.advance(at: Double(3 * n), cpu: UInt64(3 * n) * 2_000_000))
            XCTAssertEqual(run.timings.mainThreadMs, Array(repeating: 2, count: 3 * n))
            XCTAssertNil(run.advance(at: Double(3 * n + 1)))
            XCTAssertEqual(run.intervals, Array(repeating: 1_000, count: 3 * n))
            XCTAssertEqual(positions.prefix(n), positions.suffix(n))
            XCTAssertEqual(positions[n - 1], 1_920, accuracy: 0.01)
            XCTAssertEqual(positions[2 * n - 1], 0)
            for (prior, next) in zip([0] + positions, positions) {
                XCTAssertEqual(abs(next - prior), cadence.step, accuracy: 0.01)
            }
            XCTAssertEqual(updates.count, 16)
            for (tick, index) in updates.enumerated() {
                let expected = Double(n * (tick + 1)) / 16
                XCTAssertEqual(index, 2 * n + Int(ceil(expected)) - 1)
            }
        }
    }

    func testTargetRowFitsEvenWhenTheHeaderTakesAllTheExtraSpace() throws {
        let rowHeight = CGFloat(GridDensity.list.cellHeight)
        let gap = CGFloat(GridDensity.gap)
        let stride = rowHeight + gap
        let rowsHeight = 100 * stride - gap
        for offset in [0, 320, 1_920] {
            let visible = CGRect(x: 0, y: offset, width: 390, height: 650)
            let index = try XCTUnwrap(visibleRow(in: visible, documentHeight: rowsHeight + 56, count: 100))
            XCTAssertGreaterThanOrEqual(CGFloat(index) * stride, visible.minY)
            XCTAssertLessThanOrEqual(CGFloat(index) * stride + rowHeight + 56, visible.maxY)
            XCTAssertNil(visibleRow(in: visible, documentHeight: rowsHeight - 10, count: 100))
            XCTAssertNil(visibleRow(in: visible, documentHeight: rowsHeight + 650, count: 100))
        }
    }

#if DEBUG
    private static let managerCount = 16
    private static let trackedSessions = PoolState.maxTrackedTasks - managerCount

    func testMixedScrollEditsTheSameRowsAtTheTrackedLimit() throws {
        let missions = Self.managerCount
        XCTAssertGreaterThan(Self.trackedSessions, 0)
        XCTAssertLessThan(Self.trackedSessions, 100)
        let stride = CGFloat(GridDensity.list.cellHeight + GridDensity.gap)
        for hz in [60, 90, 120, 144] {
            let cadence = try XCTUnwrap(ScrollCadence(maximum: hz))
            let trace = ScrollTrace(frames: cadence.framesPerPass, shift: 0)
            let selections = try [100, Self.trackedSessions].map { sessions in
                let count = sessions + missions
                let height = CGFloat(count) * stride - CGFloat(GridDensity.gap) + 96
                return try trace.edits.sorted().map { i in
                    let clip = CGRect(x: 0, y: CGFloat(i + 1) * cadence.step, width: 390, height: 642)
                    return try XCTUnwrap(trace.matchedRow(at: i, in: clip, documentHeight: height, count: count))
                }
            }
            XCTAssertEqual(selections[0], selections[1])
            XCTAssertEqual(Set(selections[1]).count, ScrollCadence.headlineUpdates)
            XCTAssertTrue(selections[1].contains { $0 < missions })
            XCTAssertTrue(selections[1].contains { $0 >= missions })
        }
    }

    func testPairedScrollUsesTheSameEditsOneTickApart() throws {
        for hz in [60, 90, 120, 144] {
            let cadence = try XCTUnwrap(ScrollCadence(maximum: hz))
            let n = cadence.framesPerPass
            var run = ScrollRun(cadence: cadence)
            var edits: [Int] = []
            for tick in 0..<cadence.total {
                if run.advance(at: Double(tick))?.update == true { edits.append(tick % n) }
            }
            let control = ScrollTrace(frames: n, shift: 0)
            let shifted = ScrollTrace(frames: n, shift: 1)
            XCTAssertEqual(control.edits.sorted(), edits.map { min($0, n - 3) })
            XCTAssertEqual(shifted.edits.sorted(), control.edits.sorted().map { $0 + 1 })
            let selections = try [control, shifted].map { trial in
                let rows = try trial.edits.sorted().map { i in
                    let clip = CGRect(x: 0, y: CGFloat(i + 1) * cadence.step, width: 390, height: 642)
                    let row = try XCTUnwrap(trial.matchedRow(at: i, in: clip, documentHeight: 6047, count: 100))
                    XCTAssertNil(trial.matchedRow(at: i, in: clip.offsetBy(dx: 0, dy: 100), documentHeight: 6047, count: 100))
                    return row
                }
                XCTAssertEqual(Set(rows).count, 16)
                return rows
            }
            XCTAssertEqual(selections[0], selections[1])
        }
    }

    // spec[verify session.grid.layout] spec[verify session.grid.activity]
    func testFirstPassMeasuresTheMoveAndTheWorkBeforeTheNextCallback() throws {
        let trace = FirstScrollWork(frames: 2)
        XCTAssertNil(SessionGridMeasurement.active)
        defer { SessionGridMeasurement.active = nil }
        XCTAssertTrue(trace.begin(0))
        trace.moved(from: 1_000_000, to: 1_250_000)
        SessionGridMeasurement.active?.recordBody("row")
        SessionGridMeasurement.active?.recordPlacement()
        XCTAssertNil(trace.report())
        XCTAssertTrue(trace.begin(1))
        SessionGridMeasurement.active?.rebinds += 1
        trace.moved(from: 9_000_000, to: 9_500_000)
        SessionGridMeasurement.active?.recordFrames(100)
        XCTAssertNil(trace.report())
        XCTAssertFalse(trace.begin(2))
        XCTAssertNil(SessionGridMeasurement.active)
        let report = try XCTUnwrap(trace.report())
        XCTAssertEqual(report["moveMs"] as? [Double], [0.25, 0.5])
        XCTAssertEqual(report["cellBodies"] as? [Int], [1, 0])
        XCTAssertEqual(report["placements"] as? [Int], [1, 0])
        XCTAssertEqual(report["rebinds"] as? [Int], [0, 1])
        XCTAssertEqual(report["mappedFrames"] as? [Int], [0, 100])
        XCTAssertTrue(JSONSerialization.isValidJSONObject(report))

        let interrupted = FirstScrollWork(frames: 2)
        XCTAssertTrue(interrupted.begin(0))
        interrupted.moved(from: 100, to: 99)
        XCTAssertFalse(interrupted.begin(1))
        XCTAssertNil(SessionGridMeasurement.active)
        XCTAssertNil(interrupted.report())
    }

    // spec[verify session.grid.layout]
    func testFirstPassAttributesOnlyCompleteAppKitCallsToTheCurrentMove() throws {
        let trace = FirstScrollWork(frames: 2)
        defer { SessionGridMeasurement.active = nil }
        var times: [(UInt64, Double)] = [(0, 0), (500_000, 0.25), (2_000_000, 1), (2_250_000, 1.25),
                                        (3_000_000, 2), (4_000_000, 3), (5_000_000, 4), (6_000_000, 4.5)]
        func stamp() -> (UInt64, Double) {
            guard !times.isEmpty else { XCTFail("Clock read outside a move"); return (0, 0) }
            return times.removeFirst()
        }
        XCTAssertEqual(trace.event(\.nextEventMs, stamp: stamp) { 1 }, 1)
        XCTAssertTrue(trace.begin(0))
        trace.moved(from: 0, to: 0)
        trace.event(\.nextEventMs, stamp: stamp) {}
        trace.event(\.nextEventMs, stamp: stamp) {}
        trace.event(\.sendEventMs, stamp: stamp) {
            XCTAssertTrue(trace.begin(1))
            trace.moved(from: 0, to: 0)
        }
        trace.event(\.updateWindowsMs, stamp: stamp) {}
        XCTAssertFalse(trace.begin(2))
        XCTAssertEqual(trace.event(\.sendEventMs, stamp: stamp) { 2 }, 2)
        XCTAssertTrue(times.isEmpty)
        let report = try XCTUnwrap(trace.report())
        XCTAssertEqual(report["nextEventMs"] as? [Double], [0.75, 0])
        XCTAssertEqual(report["sendEventMs"] as? [Double], [0, 0])
        XCTAssertEqual(report["updateWindowsMs"] as? [Double], [0, 1])
        XCTAssertEqual(report["eventWallMs"] as? [Double], [500, 500])
        XCTAssertEqual(report["eventCalls"] as? [Int], [2, 1])
        XCTAssertEqual(report["eventsAcrossMoves"] as? [Int], [1, 0])
    }

    // spec[verify session.grid.layout]
    func testWarmupEventStartsCountingAfterTheFirstMoveReturns() throws {
        let trace = FirstScrollWork(frames: 2)
        defer { SessionGridMeasurement.active = nil }
        var clockReads = 0
        trace.event(\.sendEventMs, stamp: { clockReads += 1; return (16_000_000, 0.875) }) {
            XCTAssertTrue(trace.begin(0, at: (1_000_000, 0.125)))
            trace.moved(from: 1_000_000, to: 2_000_000)
            trace.returned(at: (3_000_000, 0.25))
            XCTAssertTrue(trace.begin(1, at: (11_000_000, 0.5)))
            trace.moved(from: 11_000_000, to: 13_000_000)
            trace.returned(at: (14_000_000, 0.75))
        }
        XCTAssertFalse(trace.begin(2))
        let report = try XCTUnwrap(trace.report())
        XCTAssertEqual(clockReads, 1)
        XCTAssertEqual(report["eventsAcrossMoves"] as? [Int], [0, 0])
        XCTAssertEqual(report["overlapParts"] as? [Int], [1, 1])
        XCTAssertEqual(report["overlapSendEventMs"] as? [Double], [8, 2])
        XCTAssertEqual(report["overlapWallMs"] as? [Double], [250, 125])
        XCTAssertEqual(report["eventCalls"] as? [Int], [0, 0])
    }

    // spec[verify session.grid.layout]
    func testEventThatDeliversTwoCallbacksKeepsOnlyItsOwnWorkInEachInterval() throws {
        let trace = FirstScrollWork(frames: 3)
        defer { SessionGridMeasurement.active = nil }
        var times: [AppKitWork.Stamp] = [(1_000_000, 0), (18_000_000, 1), (20_000_000, 2), (30_000_000, 3)]
        func stamp() -> AppKitWork.Stamp {
            guard !times.isEmpty else { XCTFail("Unexpected clock read"); return (0, 0) }
            return times.removeFirst()
        }
        XCTAssertTrue(trace.begin(0))
        trace.moved(from: 0, to: 1_000_000)
        trace.event(\.nextEventMs, stamp: stamp) {
            XCTAssertTrue(trace.begin(1, at: (3_000_000, 0.125)))
            trace.moved(from: 3_000_000, to: 6_000_000)
            trace.returned(at: (7_000_000, 0.25))
            XCTAssertTrue(trace.begin(2, at: (12_000_000, 0.5)))
            trace.moved(from: 12_000_000, to: 14_000_000)
            trace.returned(at: (15_000_000, 0.75))
        }
        trace.event(\.updateWindowsMs, stamp: stamp) {
            XCTAssertFalse(trace.begin(3, at: (21_000_000, 2.125)))
        }
        XCTAssertTrue(times.isEmpty)
        let report = try XCTUnwrap(trace.report())
        XCTAssertEqual(report["eventsAcrossMoves"] as? [Int], [1, 0, 1])
        XCTAssertEqual(report["overlapParts"] as? [Int], [1, 1, 2])
        XCTAssertEqual(report["overlapNextEventMs"] as? [Double], [2, 5, 3])
        XCTAssertEqual(report["overlapSendEventMs"] as? [Double], [0, 0, 0])
        XCTAssertEqual(report["overlapUpdateWindowsMs"] as? [Double], [0, 0, 1])
        XCTAssertEqual(report["overlapWallMs"] as? [Double], [125, 250, 375])
        XCTAssertEqual(report["moveMs"] as? [Double], [1, 3, 2])
        XCTAssertEqual(report["eventCalls"] as? [Int], [0, 0, 0])
        XCTAssertTrue(JSONSerialization.isValidJSONObject(report))
    }

    func testRunLoopSplitsWaitAndObserverWorkAtTheDisplayCallback() throws {
        let loop = ScrollRunLoop()
        loop.record(.beforeWaiting, at: (0, 0))
        loop.record(.beforeWaiting, late: true, at: (100, 0.5))
        loop.tick(at: (1_000_000, 1))
        loop.record(.afterWaiting, at: (1_250_000, 1.25))
        loop.record(.beforeWaiting, at: (2_000_000, 1.5))
        loop.tick(at: (3_000_000, 2))
        loop.record(.beforeWaiting, late: true, at: (4_000_000, 2.25))
        loop.record(.afterWaiting, at: (4_250_000, 2.5))
        loop.record(.beforeWaiting, at: (4_500_000, 2.625))
        loop.record(.beforeWaiting, late: true, at: (5_000_000, 2.75))
        loop.record(.afterWaiting, at: (5_500_000, 2.875))
        loop.tick(at: (6_000_000, 3))
        loop.tick(at: (7_000_000, 4))
        loop.record(.beforeWaiting, at: (7_500_000, 4.25))
        let report = loop.report()
        XCTAssertEqual(report["observerMs"], [500, 375, 0])
        XCTAssertEqual(report["observerCPU"], [1, 1.5, 0])
        XCTAssertEqual(report["waitMs"], [250, 375, 0])
        XCTAssertEqual(report["waitCPU"], [0.25, 0.75, 0])
    }

    func testNestedLoopResumesTheOuterObserverAfterATick() {
        let loop = ScrollRunLoop()
        loop.record(.exit, at: (0, 0)) // Start observing inside an existing loop.
        loop.tick(at: (1_000_000, 1))
        loop.record(.beforeWaiting, at: (2_000_000, 1.25))
        loop.record(.entry, at: (4_000_000, 1.5))
        loop.record(.beforeWaiting, at: (5_000_000, 1.625))
        loop.record(.beforeWaiting, late: true, at: (5_250_000, 1.75))
        loop.tick(at: (5_500_000, 2))
        loop.record(.afterWaiting, at: (5_750_000, 2.25))
        loop.record(.exit, at: (6_000_000, 2.5))
        loop.record(.beforeWaiting, late: true, at: (9_000_000, 2.75))
        loop.record(.afterWaiting, at: (9_500_000, 3))
        loop.tick(at: (10_000_000, 3.25))
        let report = loop.report()
        XCTAssertEqual(report["observerMs"], [375, 250])
        XCTAssertEqual(report["observerCPU"], [2.25, 3])
        XCTAssertEqual(report["waitMs"], [250, 500])
        XCTAssertEqual(report["waitCPU"], [0.25, 0.75])
    }

    func testPairedScrollSamplesThePreviousMoveAndExcludesWarmup() throws {
        let trace = ScrollTrace(frames: 120, shift: 0)
        let shifted = ScrollTrace(frames: 120, shift: 1)
        let band = SessionGridBand()
        let doc = SessionGridBand.Document(ids: (0..<100).map(String.init), columns: 1,
            size: CGSize(width: 366, height: 52), gap: 8, keep: [])
        band.set(doc)
        SessionGridMeasurement.active = trace.work
        defer { SessionGridMeasurement.active = nil }
        trace.work.cellBodies = 12
        for i in 0..<120 {
            XCTAssertTrue(trace.sample(cpu: UInt64(i) * 1_000_000))
            let clip = CGRect(x: 0, y: (i + 1) * 16 - 41, width: 390, height: 642)
            band.update(clip: clip, keyboard: false, pressed: false)
            if trace.edits.contains(i) {
                trace.work.lastEdited = "fixture-\(i)"
                trace.work.recordBody("fixture-\(i)")
            }
            if trace.edits.contains(i - 1) {
                trace.work.recordBody("another")
                trace.work.recordBody("fixture-\(i - 1)")
            }
        }
        XCTAssertNil(trace.report(intervals: [], edits: [], rows: []))
        XCTAssertFalse(trace.sample(cpu: 120_000_000))
        XCTAssertFalse(trace.sample(cpu: 121_000_000))
        let intervals = Array(repeating: 16.7, count: 120)
        let rows = Array(0..<16)
        XCTAssertNil(trace.report(intervals: intervals, edits: shifted.edits.sorted(), rows: rows))
        XCTAssertNil(trace.report(intervals: intervals, edits: trace.edits.sorted(), rows: Array(repeating: 1, count: 16)))
        let report = try XCTUnwrap(trace.report(intervals: intervals, edits: trace.edits.sorted(), rows: rows))
        XCTAssertEqual(Set(report.keys), ["callbackMs", "mainThreadMs", "rebinds", "cellBodies",
                                          "lastEditedBodies", "editIndices", "rowIndices"])
        XCTAssertEqual(report["rowIndices"] as? [Int], rows)
        XCTAssertEqual(report["mainThreadMs"] as? [Double], Array(repeating: 1, count: 120))
        let bodies = try XCTUnwrap(report["cellBodies"] as? [Int])
        let edited = try XCTUnwrap(report["lastEditedBodies"] as? [Int])
        XCTAssertEqual(bodies.indices.filter { bodies[$0] == 1 }, trace.edits.sorted())
        XCTAssertEqual(bodies.reduce(0, +), 16 + 2 * 16)
        XCTAssertEqual(edited.reduce(0, +), 16 + 16)
        let rebinds = try XCTUnwrap(report["rebinds"] as? [Int])
        let steps = rebinds.indices.filter { rebinds[$0] > 0 }
        // One row for prefetch and two for a reversal. The first replacement
        // is at row 4. The clip reaches row 31 on its last 16-point move.
        let expected = (4...31).map { row in
            Int(ceil(Double(row * 60 + 41) / 16)) - 1
        }
        XCTAssertEqual(steps, expected)
        XCTAssertEqual(rebinds.reduce(0, +), expected.count)
        XCTAssertEqual(steps.filter { trace.edits.contains($0 + 1) }.count, 13)
        XCTAssertEqual(steps.filter { i in shifted.edits.contains { abs($0 - i) <= 1 } }, [118])
        XCTAssertTrue(JSONSerialization.isValidJSONObject(report))
    }
#endif

    func testVisibleSessionListAtDisplayRate() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["VAPOR_SCROLL_RECEIPT"] else { throw XCTSkip("Opt-in visible display measurement") }
        let output = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        let app = NSApplication.shared
        let display = NSScreen.screens.max { $0.maximumFramesPerSecond < $1.maximumFramesPerSecond }
        guard let display, let cadence = ScrollCadence(maximum: display.maximumFramesPerSecond) else {
            let receipt: [String: Any] = ["eligible": false, "maximumDisplayHz": display?.maximumFramesPerSecond ?? 0]
            try JSONSerialization.data(withJSONObject: receipt, options: [.prettyPrinted, .sortedKeys]).write(to: output)
            throw XCTSkip("The scheduled display did not report a refresh rate")
        }

        let priorWindowCount = app.windows.count
        let originalPolicy = app.activationPolicy()
        _ = app.setActivationPolicy(.regular)
        app.finishLaunching()
        defer { _ = app.setActivationPolicy(originalPolicy) }
        // Command-line XCTest drives a CF run loop. Deliver AppKit's window-server
        // events just as NSApplication.run does in the shipping app.
#if DEBUG
        let first = FirstScrollWork(frames: cadence.framesPerPass)
#endif
        func measure<T>(_ field: WritableKeyPath<AppKitWork, Double>, _ perform: () -> T) -> T {
#if DEBUG
            first.event(field, perform)
#else
            perform()
#endif
        }
        func deliverAppEvents() {
            func next() -> NSEvent? { app.nextEvent(matching: .any, until: Date(), inMode: .default, dequeue: true) }
            while let event = measure(\.nextEventMs, next) {
                measure(\.sendEventMs) { app.sendEvent(event) }
            }
            measure(\.updateWindowsMs) { app.updateWindows() }
        }
        let now: UInt64 = 1_765_000_600
        func task(_ index: Int, headline: String) -> TaskRecord {
            TaskRecord(id: "fixture-\(index)", prompt: "Build the fixture project", title: "Verify session \(index)",
                       provider: index.isMultiple(of: 2) ? .codex : .claude, cwd: "/tmp/vapor-fixture", project: "vapor", rexSession: "fixture",
                       state: .working, headline: headline, createdAtSecs: now - 1200 - UInt64(index), updatedAtSecs: now - UInt64(index))
        }
        // spec[verify session.grid.activity]
        // Arbitrary headlines both display as Working. Exercise a visible
        // change with the same public activity markers as a live session.
        let initial = "Reading files", updated = "Editing files"
        let tasks = (0..<100).map { task($0, headline: initial) }
        XCTAssertEqual(SessionDisplay(tasks[0]).progress, initial)
        XCTAssertEqual(SessionDisplay(task(0, headline: updated)).progress, updated)
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: tasks)
        var windowModel: MainWindowModel?
        let host = NSHostingView(rootView: SnapshotRenderer.makeMainWindow(store: store) { model, _ in windowModel = model })
        let model = try XCTUnwrap(windowModel)
        // The paired cadence measurement moves the same one-column rows in every run.
        model.chooseDensity(.list)
        let size = MainWindowMetrics.compactPreviewSize
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size),
                              styleMask: [.titled], backing: .buffered, defer: false, screen: display)
        window.isReleasedWhenClosed = false
        window.title = "Vapor scroll measurement"
        defer { window.close() }
        window.contentView = host
        window.setFrameOrigin(CGPoint(x: display.visibleFrame.midX - size.width / 2, y: display.visibleFrame.midY - size.height / 2))
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.level = .floating
        app.activate()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        let visibilityDeadline = ContinuousClock.now + .seconds(3)
        while (!window.occlusionState.contains(.visible) || !model.compactLayout), ContinuousClock.now < visibilityDeadline {
            deliverAppEvents()
            try await Task.sleep(for: .milliseconds(50))
        }
        host.layoutSubtreeIfNeeded()
        guard window.occlusionState.contains(.visible), window.screen == display, host.bounds.size == size,
              model.compactLayout, model.gridColumns == 1, model.pane == .sessions, !model.compactShowsDetail else {
            return XCTFail("Expected the compact session list on the selected display")
        }
        let ids = model.layout(store).sessions.map(\.hostIdentity)
        guard ids == tasks.map(\.hostIdentity), model.drawnPending(store).isEmpty else {
            return XCTFail("The fixture and grid must list the same sessions in the same order")
        }

        func scrollViews(in view: NSView) -> [NSScrollView] {
            ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews)
        }
        let scroll = try XCTUnwrap(scrollViews(in: host).max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) })
        let document = try XCTUnwrap(scroll.documentView)
        let clip = scroll.documentVisibleRect
        guard scroll.contentView.wantsLayer, clip.minY == 0, document.bounds.height >= clip.height + 1_920,
              visibleRow(in: clip, documentHeight: document.bounds.height, count: ids.count) != nil else {
            return XCTFail("Expected the full single-column list at its first row")
        }
        let probe = ScrollDisplayProbe(scroll: scroll, cadence: cadence, ids: ids) { index, _ in
            guard store.state.tasks.indices.contains(index), store.state.tasks[index].hostIdentity == ids[index],
                  store.state.tasks[index].state == .working, store.state.tasks[index].headline == initial else { return nil }
            store.state.tasks[index] = task(index, headline: updated)
            return store.state.tasks[index].hostIdentity
        }
#if DEBUG
        probe.firstPass = first
        first.loop.start()
        defer {
            first.loop.stop()
            SessionGridMeasurement.active = nil
        }
#endif
        let link = host.displayLink(target: probe, selector: #selector(ScrollDisplayProbe.tick))
        let hz = Float(cadence.hz)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: hz, maximum: hz, preferred: hz)
        link.add(to: .main, forMode: .common)
        defer { link.invalidate() }
        let start = ContinuousClock.now
        while probe.intervals.count < cadence.total, ContinuousClock.now - start < .seconds(30) {
            deliverAppEvents()
            try await Task.sleep(for: .milliseconds(25))
        }
        link.invalidate()
        let samples = probe.intervals
        var receipt = cadence.stats(samples)
        receipt["eligible"] = true
        receipt["priorWindowCount"] = priorWindowCount
        receipt["maximumDisplayHz"] = display.maximumFramesPerSecond
        receipt["requestedHz"] = cadence.hz
        receipt["readerVersion"] = 1
        receipt["measuredIntervalsMs"] = samples
        receipt["mainThreadMs"] = probe.mainThreadMs
#if DEBUG
        receipt["configuration"] = "debug"
#else
        receipt["configuration"] = "release"
#endif
        probe.targets.add(to: &receipt)
        XCTAssertEqual(probe.mainThreadMs.count, samples.count)
        receipt["intervalsOver12_5ms"] = samples.filter { $0 > 12.5 }.count
        receipt["lateThresholdMs"] = cadence.lateThresholdMs
        receipt["scrollPointsTraversed"] = probe.distance
        receipt["visibleThroughout"] = probe.visible
        receipt["rows"] = tasks.count
        receipt["headlineUpdates"] = probe.updatedRows.count
        receipt["updatedRowIDs"] = probe.updatedRows
        receipt["updateSampleIndices"] = probe.updateSamples
#if DEBUG
        receipt["firstPass"] = first.report()
        XCTAssertNotNil(receipt["firstPass"])
        let loop = first.loop.report()
        XCTAssertTrue(loop.values.allSatisfy { $0.count == cadence.framesPerPass })
        receipt["firstRunLoop"] = loop
#endif
        receipt["steady"] = cadence.stats(Array(samples.prefix(cadence.framesPerPass)))
        receipt["returning"] = cadence.stats(Array(samples.dropFirst(cadence.framesPerPass).prefix(cadence.framesPerPass)))
        receipt["updating"] = cadence.stats(Array(samples.dropFirst(2 * cadence.framesPerPass)))
        try JSONSerialization.data(withJSONObject: receipt, options: [.prettyPrinted, .sortedKeys]).write(to: output)
        XCTAssertEqual(samples.count, cadence.total)
        XCTAssertEqual(probe.updateSamples.count, ScrollCadence.headlineUpdates)
        XCTAssertEqual(Set(probe.updatedRows).count, ScrollCadence.headlineUpdates)
        XCTAssertEqual(model.layout(store).sessions.map(\.hostIdentity), ids)
        XCTAssertTrue(probe.visible)
        XCTAssertEqual(probe.distance, 3 * 1_920, accuracy: 1)

#if DEBUG
        // Leave the baseline and its assertions intact. Compare two fresh
        // downward passes inside the same time budget. Both replay the same
        // edits to the same rows, shifted by one callback.
        var passes: [[String: Any]] = []
        // Keep the original 116-record stress pass. In a live window each
        // Mission manager consumes one of the 100 tracked session slots.
        // Drop only offscreen rows so both passes edit the same identities.
        var mixedEdits: [String]?
        let count = Self.managerCount
        let workloads = [(0, 0, tasks.count), (1, 0, tasks.count),
                         (0, count, tasks.count), (0, count, Self.trackedSessions)]
        for (shift, missionCount, sessionCount) in workloads {
            guard samples.count == cadence.total, cadence.framesPerPass >= 3 * ScrollCadence.headlineUpdates,
                  SessionGridMeasurement.active == nil, ContinuousClock.now - start < .seconds(30) else { break }
            let managers = (0..<missionCount).map { task(tasks.count + $0, headline: initial) }
            let sessionIDs = Array(ids.prefix(sessionCount))
            store.state.tasks = Array(tasks.prefix(sessionCount)) + managers
            let keyboard = app.isFullKeyboardAccessEnabled
            if missionCount > 0 {
                let managerIDs = managers.map(\.id)
                store.state.hosts = [HostSummary(hostId: "desk", name: "Desk", online: true, lastSeenSecs: now,
                                                 projectCount: 1, activeTasks: store.state.tasks.count)]
                let page = try missionPage("desk", ids: managerIDs, running: true)
                await model.missionGrid.load(MissionGridScope(store)) { _, _ in page }
                guard model.gridHasMissions(store), model.missionGrid.rows.compactMap(\.activeRunId) == managerIDs else { break }
            }
            let missions = model.missionGrid.rows.map(\.gridKey.subject)
            guard missions.count == missionCount else { break }
            let rows = missions + sessionIDs
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
            let trace = ScrollTrace(frames: cadence.framesPerPass, shift: shift)
            var retained = 0
            let trial = ScrollDisplayProbe(scroll: scroll, cadence: cadence, ids: rows) { index, tick in
                let before = store.sessionArrangement
                defer {
                    if let before, before === store.sessionArrangement { retained += 1 }
                }
                if index >= missionCount {
                    trace.work.lastEdited = rows[index]
                    return probe.changeHeadline(index - missionCount, tick)
                }
                let offset = sessionCount + index
                let manager = managers[index]
                guard store.state.tasks[offset] == manager else { return nil }
                trace.work.lastEdited = manager.hostIdentity
                let question = TaskAttention(kind: .question, message: "Which build?", sinceSecs: now)
                store.state.tasks[offset] = TaskRecord(
                    id: manager.id, prompt: manager.prompt, title: manager.title, provider: manager.provider,
                    cwd: manager.cwd, project: manager.project, rexSession: manager.rexSession, state: .waiting,
                    headline: question.message, createdAtSecs: manager.createdAtSecs, updatedAtSecs: now, attention: question)
                return missions[index]
            }
            trial.trace = trace
            SessionGridMeasurement.active = trace.work
            defer { SessionGridMeasurement.active = nil }
            let driver = host.displayLink(target: trial, selector: #selector(ScrollDisplayProbe.tick))
            driver.preferredFrameRateRange = CAFrameRateRange(minimum: hz, maximum: hz, preferred: hz)
            driver.add(to: .main, forMode: .common)
            defer { driver.invalidate() }
            while trace.valid, trial.intervals.count < cadence.framesPerPass, ContinuousClock.now - start < .seconds(30) {
                deliverAppEvents()
                try await Task.sleep(for: .milliseconds(25))
            }
            let indices = trial.updatedRows.compactMap { rows.firstIndex(of: $0) }
            guard trace.valid, trial.visible, window.screen == display, host.bounds.size == size,
                  abs(trial.distance - 1_920) <= 1,
                  Set(trial.updatedRows).count == ScrollCadence.headlineUpdates,
                  model.layout(store).sessions.map(\.hostIdentity) == sessionIDs,
                  var pass = trace.report(intervals: trial.intervals, edits: trial.updateSamples, rows: indices) else { break }
            if missionCount == 0 {
                guard passes.isEmpty || passes.first?["rowIndices"] as? [Int] == indices else { break }
                passes.append(pass)
                guard passes.count == 2 else { continue }
                receipt["paired"] = ["control": passes[0], "shifted": passes[1]]
            } else {
                let changed = indices.filter { $0 < missionCount }
                let waiting = model.missionGrid.rows.indices.filter {
                    let row = model.missionGrid.rows[$0]
                    return MissionGrid.manager(row.activeRunId, on: row.host, in: store.state.tasks, local: true)?.needsYou == true
                }
                guard !changed.isEmpty, changed.count < indices.count, changed == waiting,
                      model.gridColumns == 1, model.gridHasMissions(store), keyboard == app.isFullKeyboardAccessEnabled,
                      model.missionGrid.rows.map(\.gridKey.subject) == missions else { break }
                pass["missionRows"] = missionCount
                pass["sessionRows"] = sessionIDs.count
                pass["retainedEdits"] = retained
                pass["attentionUpdates"] = changed.count
                pass["headlineUpdates"] = indices.count - changed.count
                pass["fullKeyboardAccess"] = keyboard
                if sessionCount == tasks.count {
                    mixedEdits = trial.updatedRows
                    receipt["mixed"] = pass
                } else {
                    guard mixedEdits == trial.updatedRows, rows.count == PoolState.maxTrackedTasks else { break }
                    receipt["trackedMixed"] = pass
                }
            }
            if let data = try? JSONSerialization.data(withJSONObject: receipt, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: output, options: .atomic)
            }
        }
#endif

        // The compact grid and menu have different documents and row lifetimes.
        // Send wheel deltas to the menu's native viewport on the same display.
        window.orderOut(nil)
        for (key, linked) in [("menu", false), ("linkedMenu", true)] {
            let panel = FloatingPanel(contentRect: MenuScrollFixture.rect)
            defer { panel.close() }
            let menu = MenuScrollFixture.host(linked: linked)
            panel.contentView = menu
            panel.setFrameOrigin(NSPoint(x: display.visibleFrame.midX - panel.frame.width / 2,
                                        y: display.visibleFrame.midY - panel.frame.height / 2))
            panel.orderFrontRegardless()
            let deadline = ContinuousClock.now + .seconds(3)
            let expectedLinks = linked ? 10 + TaskPresentation.recentLimit : 0
            while (!panel.isPresented(on: display) || MenuScrollFixture.linkCount(in: menu) != expectedLinks),
                  ContinuousClock.now < deadline {
                deliverAppEvents()
                try await Task.sleep(for: .milliseconds(25))
            }
            menu.layoutSubtreeIfNeeded()
            guard panel.isPresented(on: display) else { return XCTFail("Expected the menu on the selected display") }
            let list = try XCTUnwrap(scrollViews(in: menu).first {
                ($0.documentView?.frame.height ?? 0) > $0.bounds.height + 200
            })
            XCTAssertEqual(MenuScrollFixture.linkCount(in: menu), expectedLinks)
            let pass = try MenuWheelPass(scroll: list, hz: cadence.hz)
            let driver = menu.displayLink(target: pass, selector: #selector(MenuWheelPass.tick))
            driver.preferredFrameRateRange = CAFrameRateRange(minimum: hz, maximum: hz, preferred: hz)
            driver.add(to: .main, forMode: .common)
            defer { driver.invalidate() }
            let end = ContinuousClock.now + .seconds(10)
            while pass.intervals.count < 2 * cadence.hz, ContinuousClock.now < end {
                deliverAppEvents()
                try await Task.sleep(for: .milliseconds(20))
            }
            var result = cadence.stats(pass.intervals)
            result["positions"] = pass.positions
            result["afterInput"] = pass.afterInput
            result["documentHeights"] = pass.documentHeights
            result["scrollPointsTraversed"] = zip(pass.positions, pass.positions.dropFirst()).reduce(CGFloat.zero) {
                $0 + abs($1.1 - $1.0)
            }
            result["measuredIntervalsMs"] = pass.intervals
            result["mainThreadMs"] = pass.timings.mainThreadMs
            pass.targets.add(to: &result)
            XCTAssertEqual(pass.timings.mainThreadMs.count, pass.intervals.count)
            result["visibleThroughout"] = pass.visible
            result["links"] = expectedLinks
            receipt[key] = result
            try JSONSerialization.data(withJSONObject: receipt, options: [.prettyPrinted, .sortedKeys]).write(to: output, options: .atomic)
            XCTAssertEqual(pass.intervals.count, 2 * cadence.hz)
            XCTAssertTrue(pass.visible)
            // spec[verify session.menu-bar.summaries]
            // The first input moves the clip immediately. A continuous
            // down-and-back sweep must not grow the document mid-gesture.
            XCTAssertEqual(pass.documentHeights.count, pass.intervals.count + 1)
            let initial = try XCTUnwrap(pass.documentHeights.first)
            XCTAssertGreaterThan(initial, 0)
            XCTAssertEqual(pass.afterInput.count, pass.intervals.count)
            XCTAssertGreaterThan(try XCTUnwrap(pass.afterInput.first), try XCTUnwrap(pass.positions.first))
            XCTAssertTrue(pass.documentHeights.allSatisfy { $0 == initial })
            let peak = try XCTUnwrap(pass.positions.max())
            XCTAssertGreaterThan(peak, list.contentView.bounds.height / 2)
            XCTAssertLessThan(try XCTUnwrap(pass.positions.last), peak / 2)

            // Stop at the end. The first page stays anchored while another
            // page loads, even in the menu with rich links.
            let edge = initial - list.contentView.bounds.height
            list.contentView.scroll(to: NSPoint(x: 0, y: edge))
            list.reflectScrolledClipView(list.contentView)
            let loaded = ContinuousClock.now + .seconds(4)
            while (list.documentView?.bounds.height ?? 0) <= initial, ContinuousClock.now < loaded {
                deliverAppEvents()
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertGreaterThan(list.documentView?.bounds.height ?? 0, initial)
            XCTAssertEqual(list.contentView.bounds.minY, edge, accuracy: 1)
        }

        // Reuse the same opt-in window. A reply follows the selection on the
        // next callback, before the document is necessarily ready to scroll.
        window.contentView = nil
        window.setContentSize(ReaderDisplayPass.size)
        window.setFrameOrigin(NSPoint(x: display.visibleFrame.midX - window.frame.width / 2,
                                      y: display.visibleFrame.midY - window.frame.height / 2))
        let reader = try ReaderDisplayPass(window: window, cadence: cadence)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        let ready = ContinuousClock.now + .seconds(3)
        while !window.occlusionState.contains(.visible), ContinuousClock.now < ready {
            deliverAppEvents()
            try await Task.sleep(for: .milliseconds(20))
        }
        guard window.occlusionState.contains(.visible), window.screen == display,
              reader.host.bounds.size == ReaderDisplayPass.size else {
            return XCTFail("Expected the session reader on the selected display")
        }
        let driver = reader.host.displayLink(target: reader, selector: #selector(ReaderDisplayPass.tick))
        driver.preferredFrameRateRange = CAFrameRateRange(minimum: hz, maximum: hz, preferred: hz)
        driver.add(to: .main, forMode: .common)
        defer { driver.invalidate() }
        let deadline = ContinuousClock.now + .seconds(15)
        while !reader.finished, ContinuousClock.now < deadline {
            deliverAppEvents()
            try await Task.sleep(for: .milliseconds(15))
        }
        guard reader.finished, window.screen == display, reader.host.bounds.size == ReaderDisplayPass.size else {
            return XCTFail("The selected session must open and scroll on the requested display")
        }
        let result = try await reader.receipt()
        XCTAssertEqual(result["visibleThroughout"] as? Bool, true)
        receipt["reader"] = result
        try JSONSerialization.data(withJSONObject: receipt, options: [.prettyPrinted, .sortedKeys])
            .write(to: output, options: .atomic)
#if !DEBUG
        // Temporary paired comparison on the existing isolated display.
        // Keep the ordinary three receipts intact, including any failures.
        let folder = output.deletingLastPathComponent()
        let paths = ["run-1.json", "run-2.json", "run-3.json"]
        guard folder.lastPathComponent == "release-scroll",
              let process = paths.firstIndex(of: output.lastPathComponent) else { return }
        func footprintMiB() -> Double {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride)
            let status = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            XCTAssertEqual(status, KERN_SUCCESS)
            return Double(info.phys_footprint) / 1_048_576
        }
        let end = ContinuousClock.now + .seconds(40)
        let order = process == 1 ? [true, false, false, true] : [false, true, true, false]
        for (index, project) in order.enumerated() {
            window.contentView = nil
            deliverAppEvents()
            let probe = SessionGridWidthProbe(project: project)
            XCTAssertNil(SessionGridWidthProbe.active)
            SessionGridWidthProbe.active = probe
            defer { SessionGridWidthProbe.active = nil }
            let before = footprintMiB()
            let trial = try ReaderDisplayPass(window: window, cadence: cadence)
            guard window.occlusionState.contains(.visible), window.screen == display,
                  trial.host.bounds.size == ReaderDisplayPass.size else {
                return XCTFail("Expected the paired reader on the same display")
            }
            let initial = footprintMiB()
            let link = trial.host.displayLink(target: trial, selector: #selector(ReaderDisplayPass.tick))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: hz, maximum: hz, preferred: hz)
            link.add(to: .main, forMode: .common)
            defer { link.invalidate() }
            let stop = min(end, ContinuousClock.now + .seconds(12))
            while !trial.finished, ContinuousClock.now < stop {
                deliverAppEvents()
                try await Task.sleep(for: .milliseconds(15))
            }
            guard trial.finished, window.screen == display, trial.host.bounds.size == ReaderDisplayPass.size else {
                return XCTFail("The paired reader did not complete on the selected display")
            }
            let trace = try await trial.receipt()
            XCTAssertEqual(trace["visibleThroughout"] as? Bool, true)
            let study: [String: Any] = [
                "process": process + 1, "trial": index + 1, "project": project,
                "candidates": probe.candidates, "eligible": probe.eligible,
                "oldCount": probe.oldCount, "nextCount": probe.nextCount,
                "clipHeight": probe.clip, "viewportHeight": probe.proposed,
                "intervalPlacementsBodies": probe.snapshots,
                "placements": probe.placements, "bodies": probe.bodies,
                "footprintMiB": [before, initial, footprintMiB()], "reader": trace
            ]
            let file = folder.appendingPathComponent("resize-\(process + 1)-\(index + 1).json")
            try JSONSerialization.data(withJSONObject: study, options: [.sortedKeys]).write(to: file, options: .atomic)
            XCTAssertEqual(probe.snapshots.map { $0[0] }, [0, 1, 2])
        }
#endif
    }
}

/// One second down and one back. AppKit can combine wheel deltas. Record the
/// position at the next display callback, including when it did not change.
@MainActor
private final class MenuWheelPass: NSObject {
    let scroll: NSScrollView
    let hz: Int
    private let down: NSEvent, up: NSEvent
    private(set) var targets: ScrollTargets
    private var warmup = 12
    private(set) var timings = ScrollTimings()
    var intervals: [Double] { timings.intervals }
    private(set) var positions: [CGFloat] = []
    private(set) var documentHeights: [CGFloat] = []
    private(set) var afterInput: [CGFloat] = []
    private(set) var visible = true

    init(scroll: NSScrollView, hz: Int) throws {
        self.scroll = scroll
        self.hz = hz
        self.targets = ScrollTargets(count: 2 * hz)
        let height = try XCTUnwrap(scroll.documentView).bounds.height - scroll.contentView.bounds.height
        let step = max(1, Int32((height - 12) / CGFloat(hz)))
        func event(_ y: Int32) throws -> NSEvent {
            let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                             wheelCount: 2, wheel1: y, wheel2: 0, wheel3: 0))
            return try XCTUnwrap(NSEvent(cgEvent: wheel))
        }
        down = try event(-step)
        up = try event(step)
    }

    @objc func tick(_ link: CADisplayLink) {
        guard warmup == 0 else { warmup -= 1; return }
        let time = CACurrentMediaTime()
        timings.sample(at: time, cpu: clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID))
        visible = visible && scroll.window?.occlusionState.contains(.visible) == true
        positions.append(scroll.contentView.bounds.minY)
        documentHeights.append(scroll.documentView?.bounds.height ?? 0)
        guard intervals.count < 2 * hz else { link.invalidate(); return }
        let move = targets.begin(at: time, target: link.targetTimestamp)
        defer { targets.finish(move, at: CACurrentMediaTime()) }
        scroll.contentView.scrollWheel(with: intervals.count < hz ? down : up)
        afterInput.append(scroll.contentView.bounds.minY)
    }
}

@MainActor
private final class ScrollDisplayProbe: NSObject {
    private let scroll: NSScrollView
    private let ids: [String]
#if DEBUG
    var firstPass: FirstScrollWork?
    var trace: ScrollTrace?
#endif
    let changeHeadline: (Int, Int) -> String?
    private var run: ScrollRun
    private(set) var targets: ScrollTargets
    private var warmup = 12
    var intervals: [Double] { run.intervals }
    var mainThreadMs: [Double] { run.timings.mainThreadMs }
    private(set) var distance: CGFloat = 0
    private(set) var visible = true
    private(set) var updatedRows: [String] = []
    private(set) var updateSamples: [Int] = []

    init(scroll: NSScrollView, cadence: ScrollCadence, ids: [String], changeHeadline: @escaping (Int, Int) -> String?) {
        self.scroll = scroll
        self.ids = ids
        self.run = ScrollRun(cadence: cadence)
        self.targets = ScrollTargets(count: cadence.total)
        self.changeHeadline = changeHeadline
    }

    @objc func tick(_ link: CADisplayLink) {
        guard warmup == 0 else { warmup -= 1; return }
        visible = visible && scroll.window?.occlusionState.contains(.visible) == true
        let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let time = CACurrentMediaTime()
        guard let move = run.advance(at: time, cpu: cpu) else { return }
        let target = targets.begin(at: time, target: link.targetTimestamp)
        defer { targets.finish(target, at: CACurrentMediaTime()) }
#if DEBUG
        // Both clocks use the same sample after the visibility query.
        // The event clock excludes work from this sample through return.
        if let firstPass {
            firstPass.loop.tick(at: (cpu, time))
            if !firstPass.begin(run.intervals.count, at: (cpu, time)) {
                firstPass.loop.stop()
                self.firstPass = nil
            }
        }
        defer { firstPass?.returned() }
        if let trace, !trace.sample(cpu: cpu) {
            link.invalidate()
            return
        }
        let update = trace?.edits.contains(run.intervals.count) ?? move.update
#else
        let update = move.update
#endif
        let clip = scroll.contentView
        let old = clip.bounds.minY
        clip.scroll(to: CGPoint(x: 0, y: move.y))
        scroll.reflectScrolledClipView(clip)
#if DEBUG
        firstPass?.moved(from: cpu, to: clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID))
#endif
        guard clip.bounds.minY != old, abs(clip.bounds.minY - move.y) <= 1 else {
#if DEBUG
            if let trace { trace.valid = false; return }
#endif
            return XCTFail("Each sample must advance the list to its requested position")
        }
        distance += abs(clip.bounds.minY - old)

        guard update else { return }
        let index = scroll.documentView.flatMap { document -> Int? in
            let visible = scroll.documentVisibleRect
#if DEBUG
            if let trace {
                return trace.matchedRow(at: run.intervals.count, in: visible,
                                        documentHeight: document.bounds.height, count: ids.count)
            }
#endif
            return visibleRow(in: visible, documentHeight: document.bounds.height, count: ids.count)
        }
        guard let index, let id = changeHeadline(index, updatedRows.count + 1), id == ids[index] else {
#if DEBUG
            if let trace { trace.valid = false; return }
#endif
            return XCTFail("A headline change must target a visible working session")
        }
        updatedRows.append(id)
        updateSamples.append(run.intervals.count)
    }
}
