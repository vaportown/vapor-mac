// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

// The Mac's side of chunked capture: the microphone, system sleep, and the idle-sleep
// assertion, behind the protocols the pipeline in VaporMacCore takes.
//
// Nothing constructs these today. Chunked capture is off (see `ChunkedCaptureSwitch`): the
// sleep events and the power assertion cannot be made without a switch that is on, and the
// microphone source refuses to start without one. No test constructs or starts them: tests
// use stub sources. A capture observes both event sources through `CombinedSystemEvents`,
// microphone first, then sleep.
#if os(macOS)
import AppKit
import AVFoundation
import Foundation
import os
import VaporMacCore

/// The default input device through `AVAudioEngine`, converted to mono Float32 at `rate`.
///
/// A configuration change is reported as `deviceChanged`: the engine stops itself on any
/// device change, an output one included, so the recording pauses with "audio device
/// changed" until the person resumes it on whatever input is there then.
public final class MicrophoneCaptureSource: CaptureAudioSource, CaptureSystemEvents, @unchecked Sendable {
    public let rate: Int64
    private let captureSwitch: ChunkedCaptureSwitch
    private let state = OSAllocatedUnfairLock<State>(uncheckedState: State())

    private struct State {
        var engine: AVAudioEngine?
        var configurationObserver: NSObjectProtocol?
        var handler: (@Sendable (CaptureSystemEvent) -> Void)?
    }

    public enum StartError: Error, Equatable {
        case switchedOff
        case noInput
    }

    public init(switch captureSwitch: ChunkedCaptureSwitch, rate: Int64 = 16_000) {
        self.captureSwitch = captureSwitch
        self.rate = rate
    }

    public func start(deliver: @escaping @Sendable (UnsafeBufferPointer<Float>) -> Void) throws {
        guard captureSwitch.isOn else { throw StartError.switchedOff }
        stop()
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let hardware = input.outputFormat(forBus: 0)
        guard hardware.sampleRate > 0, hardware.channelCount > 0,
              let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(rate), channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: hardware, to: target)
        else { throw StartError.noInput }
        input.installTap(onBus: 0, bufferSize: 1024, format: hardware, block: Self.tap(converter, hardware, target, deliver: deliver))
        engine.prepare()
        do { try engine.start() } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        let observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                                              queue: nil) { [weak self] _ in
            self?.send(.deviceChanged)
        }
        state.withLockUnchecked {
            $0.engine = engine
            $0.configurationObserver = observer
        }
    }

    public func stop() {
        let (engine, observer) = state.withLockUnchecked { state -> (AVAudioEngine?, NSObjectProtocol?) in
            defer {
                state.engine = nil
                state.configurationObserver = nil
            }
            return (state.engine, state.configurationObserver)
        }
        if let observer { NotificationCenter.default.removeObserver(observer) }
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
    }

    public func observe(_ handler: @escaping @Sendable (CaptureSystemEvent) -> Void) {
        state.withLockUnchecked { $0.handler = handler }
    }

    public func stopObserving() {
        state.withLockUnchecked { $0.handler = nil }
    }

    private func send(_ event: CaptureSystemEvent) {
        state.withLockUnchecked { $0.handler }?(event)
    }

    private static func tap(_ converter: AVAudioConverter, _ hardware: AVAudioFormat, _ target: AVAudioFormat,
                            deliver: @escaping @Sendable (UnsafeBufferPointer<Float>) -> Void) -> AVAudioNodeTapBlock {
        { buffer, _ in
            let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * target.sampleRate / hardware.sampleRate)) + 16
            guard let converted = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
            var error: NSError?
            let pending = OSAllocatedUnfairLock(uncheckedState: Optional(buffer))
            converter.convert(to: converted, error: &error) { _, status in
                pending.withLockUnchecked { next in
                    status.pointee = next == nil ? .noDataNow : .haveData
                    defer { next = nil }
                    return next
                }
            }
            guard error == nil, converted.frameLength > 0, let channel = converted.floatChannelData?[0] else { return }
            deliver(UnsafeBufferPointer(start: channel, count: Int(converted.frameLength)))
        }
    }
}

/// The Mac going to sleep, from the shared workspace's notification centre.
public final class WorkspaceSleepEvents: CaptureSystemEvents, @unchecked Sendable {
    private let observer = OSAllocatedUnfairLock<NSObjectProtocol?>(uncheckedState: nil)

    /// Nil when the switch is off.
    public init?(_ captureSwitch: ChunkedCaptureSwitch) {
        guard captureSwitch.isOn else { return nil }
    }

    public func observe(_ handler: @escaping @Sendable (CaptureSystemEvent) -> Void) {
        stopObserving()
        let token = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil,
                                                                      queue: nil) { _ in handler(.willSleep) }
        observer.withLockUnchecked { $0 = token }
    }

    public func stopObserving() {
        if let token = observer.withLockUnchecked({ state -> NSObjectProtocol? in
            defer { state = nil }
            return state
        }) {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
    }
}

/// Keeps the Mac from idle sleep while listening; the display may still sleep.
public final class IdleSleepAssertion: CapturePowerAssertion, @unchecked Sendable {
    private let activity = OSAllocatedUnfairLock<NSObjectProtocol?>(uncheckedState: nil)

    /// Nil when the switch is off: nothing in a shipped build can keep the Mac awake through it.
    public init?(_ captureSwitch: ChunkedCaptureSwitch) {
        guard captureSwitch.isOn else { return nil }
    }

    public func hold(reason: String) {
        activity.withLockUnchecked { current in
            guard current == nil else { return }
            current = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: reason)
        }
    }

    public func release() {
        if let token = activity.withLockUnchecked({ state -> NSObjectProtocol? in
            defer { state = nil }
            return state
        }) {
            ProcessInfo.processInfo.endActivity(token)
        }
    }
}
#endif
