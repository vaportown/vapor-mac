// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import Foundation

/// CI only: checks the speech service in the packaged app, on a hosted runner, never on a
/// person's screen. It overrides no window, focuses nothing, injects no input, and opens no
/// web view or microphone: the shipped service refuses every start.
@MainActor
enum SpeechServiceJourney {
    static var isRequested: Bool { outputDirectory != nil }

    private static var outputDirectory: URL? {
        guard let path = ProcessInfo.processInfo.environment["VAPOR_MAC_SPEECH_SERVICE_JOURNEY"], !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// Connects to the bundled service, then exits: 0 with the report written, else 1.
    static func startIfRequested() {
        guard let outputDirectory else { return }
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        Task { @MainActor in
            do {
                let report = try await SpeechServiceLink.checkBundledService(build: build)
                try (report + "\n").write(to: outputDirectory.appendingPathComponent("speech-service.txt"), atomically: true, encoding: .utf8)
                Foundation.exit(0)
            } catch {
                fputs("Speech service journey failed: \(error)\n", stderr)
                Foundation.exit(1)
            }
        }
    }
}
#endif
