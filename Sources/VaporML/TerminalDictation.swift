// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
  import AVFoundation
  import Foundation
  import VaporMacCore

  /// The terminal owns this headless process through its standard input. No recording starts
  /// during app launch, and losing the terminal closes the input and stops the microphone.
  public enum TerminalDictation {
    @MainActor private final class Lifecycle {
      var recording = false
      var interrupted = false
      var transcript = TerminalMeetingStream()
    }

    private static func write(_ events: [TerminalMeetingStream.Event]) -> Bool {
      do {
        for event in events {
          var data = try JSONEncoder().encode(event)
          data.append(10)
          try FileHandle.standardOutput.write(contentsOf: data)
        }
        return true
      } catch {
        return false
      }
    }

    @discardableResult
    private static func emit(_ kind: String, _ text: String) -> Bool {
      write([.init(kind, text)])
    }

    @MainActor
    public static func run() async -> Int32 {
      await record(meeting: false)
    }

    @MainActor
    public static func runMeeting() async -> Int32 {
      guard TerminalMeetingGate.admit(input: STDIN_FILENO, output: STDOUT_FILENO,
                                      foreground: TerminalMeetingGate.foreground()) else { return 64 }
      return await record(meeting: true)
    }

    @MainActor
    private static func record(meeting: Bool) async -> Int32 {
      guard ModelArtifactStore.shared.isParakeetInstalled() else {
        emit("error", "Download the speech model in Vapor Settings before dictating.")
        return 1
      }
      let stop = AsyncStream<Void>.makeStream()
      let lifecycle = Lifecycle()
      let requestStop = { @MainActor in
        if !lifecycle.recording {
          // The terminal may close while macOS is still displaying its permission prompt.
          if !meeting { emit("final", "") }
          Foundation.exit(0)
        }
        stop.continuation.yield(())
        stop.continuation.finish()
      }
      let input = FileHandle.standardInput
      input.readabilityHandler = { handle in
        _ = handle.availableData
        Task { @MainActor in requestStop() }
      }
      let maximumDuration = Task {
        if meeting {
          let end = ContinuousClock.now + .seconds(TerminalMeetingStream.maximumSeconds)
          while ContinuousClock.now < end {
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            if !TerminalMeetingGate.connected() {
              lifecycle.interrupted = true
              break
            }
          }
        } else {
          do { try await Task.sleep(for: .seconds(120)) } catch { return }
        }
        requestStop()
      }
      defer {
        input.readabilityHandler = nil
        maximumDuration.cancel()
      }
      guard await AVCaptureDevice.requestAccess(for: .audio) else {
        emit("error", "Microphone access is required for dictation.")
        return 1
      }
      let socket = VaporMLServer.defaultSocketPath()
      let backend: any TranscriberBackend =
        FileManager.default.fileExists(atPath: socket)
        ? TerminalSpeechClient(socket: socket) : NativeSpeechBackend.current()
      let engine = RealtimeDictationEngine(backend: backend)
      engine.onCaptureLost = {
        lifecycle.interrupted = true
        requestStop()
      }
      engine.onTranscriptUpdate = { committed, preview in
        if meeting {
          let events = lifecycle.transcript.update(committed, preview: preview)
          if !write(events) || lifecycle.transcript.closed {
            lifecycle.interrupted = true
            requestStop()
          }
        } else {
          emit("preview", [committed, preview].filter { !$0.isEmpty }.joined(separator: " "))
        }
      }
      if meeting && !TerminalMeetingGate.connected() { return 1 }
      do { try engine.startMicrophoneCapture() } catch {
        emit("error", error.localizedDescription)
        return 1
      }
      lifecycle.recording = true
      if !emit("recording", "") { requestStop() }
      for await _ in stop.stream { break }
      maximumDuration.cancel()
      let text = await engine.finishRecording()
      if meeting {
        let interrupted = lifecycle.interrupted || engine.lastError != nil
        let events = lifecycle.transcript.finish(text, interrupted: interrupted)
        return write(events) && events.last?.kind == "finished" ? 0 : 1
      }
      if let message = engine.lastError {
        emit("error", message)
        return 1
      }
      emit("final", text)
      return 0
    }
  }

  /// Reuse the running app's warm recognizer over its private Unix socket. The standalone
  /// recorder can use the same verified on-device model if the desktop app is closed.
  private struct TerminalSpeechClient: TranscriberBackend {
    let socket: String
    let modelId = "local-speech-service"
    let attribution: String? = nil

    func preview(samples16kHz: [Float]) async throws -> (text: String, isFinalQuality: Bool) {
      let result = try await request(samples16kHz, partial: true)
      return (result.text, result.previewIsFinalQuality == true)
    }

    func transcribe(samples16kHz: [Float], isPartial: Bool) async throws -> String {
      try await request(samples16kHz, partial: isPartial).text
    }

    private func request(_ samples16kHz: [Float], partial: Bool) async throws -> MLTranscribeResponse {
      let body = try JSONEncoder().encode(
        MLTranscribeRequest(
          pcmBase64: samples16kHz.withUnsafeBytes { Data($0).base64EncodedString() },
          partialPreview: partial))
      return try await Task.detached {
        let curl = Process()
        let input = Pipe()
        let output = Pipe()
        curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        curl.arguments = [
          "--disable", "--noproxy", "*", "--silent", "--fail", "--max-time", "60",
          "--unix-socket", socket, "--header", "Content-Type: application/json",
          "--data-binary", "@-", "http://localhost/v1/ml/transcribe",
        ]
        curl.standardInput = input
        curl.standardOutput = output
        curl.standardError = FileHandle.nullDevice
        try curl.run()
        do {
          try input.fileHandleForWriting.write(contentsOf: body)
          try input.fileHandleForWriting.close()
        } catch {
          try? input.fileHandleForWriting.close()
          curl.waitUntilExit()
          throw error
        }
        let data = try output.fileHandleForReading.readToEnd() ?? Data()
        curl.waitUntilExit()
        guard curl.terminationStatus == 0 else { throw URLError(.cannotConnectToHost) }
        return try JSONDecoder().decode(MLTranscribeResponse.self, from: data)
      }.value
    }
  }
#endif
