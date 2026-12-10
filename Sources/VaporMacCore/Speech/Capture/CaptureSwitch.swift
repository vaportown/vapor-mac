// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

// How chunked capture is off. Every entry point of this folder (`ChunkedCapture.start`,
// `open`, `resume`, and `discard`, `RecordingRecovery`, `LegacyDictationMigration`, the
// POSIX file system) and the Mac's adapters take a `ChunkedCaptureSwitch` and refuse, before
// they touch a file, the microphone, an observer, or a power assertion, unless it is on.
//
// The only switch that exists in a shipped build is `.off`. The initialiser is
// `fileprivate`, so only this file can make a switch, and this file makes two: `.off`, and
// `onForTesting`, which is compiled only in debug builds (`#if DEBUG`, absent from the
// release build the app ships as) and is internal, so only this module's `@testable` tests
// can name it. The type has no raw value and is not `Codable`, so no setting, user default,
// environment variable, launch argument, or file can be decoded into it. A test pins this
// file's code token by token and scans every source for any other way in.

/// Whether chunked capture may run.
///
/// Before anyone turns this on, all of these must be true:
/// - Audio at rest is sealed. Today a chunk is plain 16-bit PCM in a 0700 folder.
/// - Discard removes or trashes the audio. `ChunkedCapture.discard` and
///   `RecordingRecovery.discard` write the manifest's `discard` line, and nothing removes the
///   chunk files yet: removing the bytes belongs with the trash rule. Until then a discarded
///   recording's audio stays on disk, unsealed.
/// - A recovered recording is offered to the person: `RecordingRecovery.scan` reports, and
///   nothing shows its offers yet.
/// - The migration of the old recovery files is offered and wired to a launch path; today
///   nothing calls it.
/// - The microphone source rewires itself on a device change. Today it pauses the recording
///   with `deviceChanged`, and the person resumes.
/// - A release that reads every line such a build writes has shipped first: the manifest's
///   `app_gone`, `app_back`, and `input` lines and the `vaporQuit`, `vaporQuitUnexpectedly`,
///   `serviceStopped`, and `sessionSwitched` pauses, which an older reader takes as damage. A test beside the
///   pin of this file requires their round trips whenever this file is on outside `#if DEBUG`.
/// - The session secret and the device audio key are kept in the keychain, with the
///   entitlements for both groups; today the service keeps its session item in memory.
/// - The real-Mac checks pass on a signed bundle: sleep, a fast user switch, a change of input
///   device, the service's identity check, and a logout while recording (which pause the
///   recording gets, and its words).
public struct ChunkedCaptureSwitch: Sendable, Equatable {
    public let isOn: Bool

    fileprivate init(isOn: Bool) {
        self.isOn = isOn
    }

    /// The switch in every shipped configuration.
    public static let off = ChunkedCaptureSwitch(isOn: false)

    #if DEBUG
    /// For this module's tests only: absent from release builds, internal to the module.
    static let onForTesting = ChunkedCaptureSwitch(isOn: true)
    #endif
}
