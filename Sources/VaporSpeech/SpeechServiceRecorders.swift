// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import VaporSpeechCore

// The speech service's recorder, chosen by the capture switch. With the switch off, the one
// value every shipped build has, it is `SwitchedOffRecorder`, which holds no capture, source,
// file system, or path and refuses every start. With the switch on it is `CaptureRecorder`
// over chunked capture from the microphone, sealed at rest by `keys`, in `root`; without a key
// store or a usable folder it is still the switched-off recorder, so a switch that is on
// cannot record unsealed audio or pick a folder of its own.

public enum SpeechServiceRecorders {
    /// What a chunked capture is made of, apart from the switch and its mode.
    public struct Parts {
        public var keys: any AudioKeyStore
        /// The recordings folder, an absolute path that exists.
        public var root: String
        /// This device's id, written into each manifest.
        public var device: String
        /// The microphone with its device changes, sleep events, and the idle-sleep assertion;
        /// tests give stubs.
        public var source: (ChunkedCaptureSwitch) -> CaptureAudioSource & CaptureSystemEvents
        public var sleep: (ChunkedCaptureSwitch) -> CaptureSystemEvents?
        /// This user's session leaving the console.
        public var console: (ChunkedCaptureSwitch) -> CaptureSystemEvents?
        public var power: (ChunkedCaptureSwitch) -> CapturePowerAssertion?

        public init(keys: any AudioKeyStore, root: String, device: String,
                    source: @escaping (ChunkedCaptureSwitch) -> CaptureAudioSource & CaptureSystemEvents = { MicrophoneCaptureSource(switch: $0) },
                    sleep: @escaping (ChunkedCaptureSwitch) -> CaptureSystemEvents? = { SystemSleepEvents($0) },
                    console: @escaping (ChunkedCaptureSwitch) -> CaptureSystemEvents? = { ConsoleSessionEvents($0) },
                    power: @escaping (ChunkedCaptureSwitch) -> CapturePowerAssertion? = { IdleSleepAssertion($0) }) {
            self.keys = keys
            self.root = root
            self.device = device
            self.source = source
            self.sleep = sleep
            self.console = console
            self.power = power
        }
    }

    /// The recorder for `captureSwitch`: chunked capture only when it is on and `parts` are given.
    public static func make(switch captureSwitch: ChunkedCaptureSwitch, parts: Parts?) -> SpeechServiceRecorder {
        guard captureSwitch.isOn, let parts, let power = parts.power(captureSwitch),
              POSIXCaptureFileSystem(captureSwitch, root: parts.root) != nil else {
            return SwitchedOffRecorder()
        }
        return CaptureRecorder { mode in
            // Each recording gets its own file system handle, microphone source, and events.
            let files = POSIXCaptureFileSystem(captureSwitch, root: parts.root)!
            let source = parts.source(captureSwitch)
            let events: [CaptureSystemEvents] = [source] + [parts.sleep(captureSwitch), parts.console(captureSwitch)].compactMap { $0 }
            return ChunkedCapture(switch: captureSwitch, atRest: .sealed(parts.keys), files: files, source: source,
                                  clock: SystemCaptureClock(), disk: VolumeDiskSpace(path: parts.root), power: power,
                                  events: CombinedSystemEvents(events), settings: CaptureSettings(device: parts.device, mode: mode))
        }
    }
}
#endif
