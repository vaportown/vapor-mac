// Chunked capture is off in every build that ships, until audio at rest is sealed (slice
// 24.4) and a recovered recording can be offered back to the person.
//
// How it is off: every entry point of this folder (`ChunkedCapture.start` and `open`,
// `RecordingRecovery`, `LegacyDictationMigration`) takes a `ChunkedCaptureSwitch` and refuses,
// before it touches a file, the microphone, or a power assertion, unless the switch is on.
// The only switch code outside this module can name is `.off`; the initialiser that makes an
// on switch is internal, so only this module's own `@testable` tests can make one. No setting,
// user default, environment variable, or launch argument is read into it, and no code in the
// app, its interface, or the phone app names this folder's types (a test reads the sources to
// check both).

/// Whether chunked capture may run.
public struct ChunkedCaptureSwitch: Sendable, Equatable {
    public let isOn: Bool

    /// The switch in every shipped configuration.
    public static let off = ChunkedCaptureSwitch(isOn: false)

    /// Internal on purpose: outside this module only `.off` exists.
    init(isOn: Bool) {
        self.isOn = isOn
    }
}
