// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

// The Mac's side of chunked capture: the microphone, system sleep, and the idle-sleep
// assertion, behind the protocols the pipeline in VaporSpeechCore takes. They are sources of the
// speech service's executable, so only the service links them.
//
// Only `SpeechServiceRecorders` makes them, and only with a capture switch that is on, which no
// shipped build has: the sleep events and the power assertion cannot be made without one, and
// the microphone source refuses to start without one. No test starts them: tests use stub
// sources. A capture observes both event sources through `CombinedSystemEvents`, microphone
// first, then sleep.
#if os(macOS)
import AVFAudio
import CoreAudio
import Foundation
import IOKit
import IOKit.pwr_mgt
import os
import SystemConfiguration
import VaporSpeechCore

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

extension MicrophoneCaptureSource: CaptureInputDevice {
    public var inputUID: String? { Self.defaultInputString(kAudioDevicePropertyDeviceUID) }
    public var inputName: String? { Self.defaultInputString(kAudioObjectPropertyName) }

    /// A string property of the default input device, read from CoreAudio; nil when there is
    /// no default input or it has no such property.
    private static func defaultInputString(_ selector: AudioObjectPropertySelector) -> String? {
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown
        else { return nil }
        var text: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        address.mSelector = selector
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &text) == noErr, let text else { return nil }
        return text.takeRetainedValue() as String
    }
}

/// The Mac going to sleep, from IOKit's system power notifications (no AppKit, so the speech
/// service links none). While a recording listens, the sleep waits: the capture pauses on
/// `willSleep`, and only once that pause is on disk (`listeningEnded`) is the sleep allowed,
/// or after `CaptureSleepHold.maxHoldMs` if it never comes. With nothing listening it is
/// allowed at once. The registration outlives `stopObserving` until no sleep is waiting.
public final class SystemSleepEvents: CaptureSystemEvents, @unchecked Sendable {
    private struct Registration {
        var port: IONotificationPortRef
        var notifier: io_object_t
        var root: io_connect_t
        var context: Unmanaged<SystemSleepEvents>
    }

    private struct State {
        var registration: Registration?
        var handler: (@Sendable (CaptureSystemEvent) -> Void)?
        var hold = CaptureSleepHold<Int>()
        /// `stopObserving` came while a sleep waited: deregister once it is let go.
        var closing = false
    }

    private let state = OSAllocatedUnfairLock<State>(uncheckedState: State())
    private let queue = DispatchQueue(label: "town.vapor.mac.speech.sleep")
    private let clock = SystemSpeechServiceClock()

    /// Nil when the switch is off.
    public init?(_ captureSwitch: ChunkedCaptureSwitch) {
        guard captureSwitch.isOn else { return nil }
    }

    public func observe(_ handler: @escaping @Sendable (CaptureSystemEvent) -> Void) {
        let reused = state.withLockUnchecked { current -> Bool in
            guard current.registration != nil else { return false }
            // A sleep still waits from the last run: keep its registration.
            current.handler = handler
            current.closing = false
            return true
        }
        if reused { return }
        let context = Unmanaged.passRetained(self)
        var port: IONotificationPortRef?
        var notifier: io_object_t = 0
        let root = IORegisterForSystemPower(context.toOpaque(), &port, { refcon, _, message, argument in
            guard let refcon else { return }
            Unmanaged<SystemSleepEvents>.fromOpaque(refcon).takeUnretainedValue().power(message, argument)
        }, &notifier)
        guard root != 0, let port else {
            context.release()
            return
        }
        IONotificationPortSetDispatchQueue(port, queue)
        state.withLockUnchecked {
            $0.registration = Registration(port: port, notifier: notifier, root: root, context: context)
            $0.handler = handler
            $0.closing = false
        }
    }

    public func stopObserving() {
        let registration = state.withLockUnchecked { current -> Registration? in
            current.handler = nil
            guard !current.hold.isHolding else {
                current.closing = true
                return nil
            }
            defer { current.registration = nil }
            return current.registration
        }
        registration.map(Self.tearDown)
    }

    /// The capture's pause is on disk: every waiting sleep goes, then a stopped observer
    /// deregisters.
    public func listeningEnded() {
        let (registration, tokens, closing) = state.withLockUnchecked { current -> (Registration?, [Int], Bool) in
            let tokens = current.hold.release()
            let closing = current.closing
            let registration = current.registration
            if closing {
                current.registration = nil
                current.closing = false
            }
            return (registration, tokens, closing)
        }
        guard let registration else { return }
        for token in tokens { IOAllowPowerChange(registration.root, token) }
        if closing { Self.tearDown(registration) }
    }

    private static func tearDown(_ registration: Registration) {
        var notifier = registration.notifier
        IODeregisterForSystemPower(&notifier)
        IOServiceClose(registration.root)
        IONotificationPortDestroy(registration.port)
        registration.context.release()
    }

    // `iokit_common_msg(0x270)` and `(0x280)`, macros Swift does not import.
    private static let canSystemSleep: natural_t = 0xE000_0270
    private static let systemWillSleep: natural_t = 0xE000_0280

    private func power(_ message: natural_t, _ argument: UnsafeMutableRawPointer?) {
        let token = Int(bitPattern: argument)
        switch message {
        case Self.systemWillSleep:
            let now = clock.monotonicMs()
            let (root, handler, atOnce) = state.withLockUnchecked { current -> (io_connect_t?, (@Sendable (CaptureSystemEvent) -> Void)?, Int?) in
                guard let registration = current.registration else { return (nil, nil, nil) }
                let release = current.hold.willSleep(token, listening: current.handler != nil, now: now)
                return (registration.root, current.handler, release)
            }
            guard let root else { return }
            if let atOnce {
                IOAllowPowerChange(root, atOnce)
                return
            }
            handler?(.willSleep)
            queue.asyncAfter(deadline: .now() + .milliseconds(Int(CaptureSleepHold<Int>.maxHoldMs))) { [weak self] in self?.expire() }
        case Self.canSystemSleep:
            if let root = state.withLockUnchecked({ $0.registration?.root }) { IOAllowPowerChange(root, token) }
        default:
            break
        }
    }

    /// A sleep whose wait ran out goes without the pause.
    private func expire() {
        let now = clock.monotonicMs()
        let (registration, tokens, closing) = state.withLockUnchecked { current -> (Registration?, [Int], Bool) in
            let tokens = current.hold.expired(now: now)
            let closing = current.closing && !current.hold.isHolding
            let registration = current.registration
            if closing {
                current.registration = nil
                current.closing = false
            }
            return (registration, tokens, closing)
        }
        guard let registration else { return }
        for token in tokens { IOAllowPowerChange(registration.root, token) }
        if closing { Self.tearDown(registration) }
    }
}

/// This user's session leaving the console (a fast user switch, or the login window), from the
/// System Configuration dynamic store's console-user key (`SCDynamicStoreKeyCreateConsoleUser`):
/// on each change, a console user other than this process's user is `sessionSwitched`. The console user is read
/// with `SCDynamicStoreCopyConsoleUser`, so the service links no CoreGraphics.
public final class ConsoleSessionEvents: CaptureSystemEvents, @unchecked Sendable {
    private struct State {
        var store: SCDynamicStore?
        var context: Unmanaged<ConsoleSessionEvents>?
        var handler: (@Sendable (CaptureSystemEvent) -> Void)?
    }

    private let state = OSAllocatedUnfairLock<State>(uncheckedState: State())
    private let queue = DispatchQueue(label: "town.vapor.mac.speech.console")

    /// Nil when the switch is off.
    public init?(_ captureSwitch: ChunkedCaptureSwitch) {
        guard captureSwitch.isOn else { return nil }
    }

    public func observe(_ handler: @escaping @Sendable (CaptureSystemEvent) -> Void) {
        stopObserving()
        let retained = Unmanaged.passRetained(self)
        var context = SCDynamicStoreContext(version: 0, info: retained.toOpaque(), retain: nil, release: nil, copyDescription: nil)
        guard let store = SCDynamicStoreCreate(nil, "town.vapor.mac.speech" as CFString, { store, _, info in
            guard let info else { return }
            Unmanaged<ConsoleSessionEvents>.fromOpaque(info).takeUnretainedValue().changed(store)
        }, &context) else {
            retained.release()
            return
        }
        let key = SCDynamicStoreKeyCreateConsoleUser(nil)
        guard SCDynamicStoreSetNotificationKeys(store, [key] as CFArray, nil), SCDynamicStoreSetDispatchQueue(store, queue) else {
            retained.release()
            return
        }
        state.withLockUnchecked {
            $0.store = store
            $0.context = retained
            $0.handler = handler
        }
    }

    public func stopObserving() {
        let (store, context) = state.withLockUnchecked { current -> (SCDynamicStore?, Unmanaged<ConsoleSessionEvents>?) in
            defer { current = State() }
            return (current.store, current.context)
        }
        if let store { SCDynamicStoreSetDispatchQueue(store, nil) }
        context?.release()
    }

    private func changed(_ store: SCDynamicStore) {
        guard let handler = state.withLockUnchecked({ $0.handler }) else { return }
        var uid: uid_t = 0
        if SCDynamicStoreCopyConsoleUser(store, &uid, nil) == nil || uid != getuid() { handler(.sessionSwitched) }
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
