import CryptoKit
import Foundation
import WhistleRuntime
import VaporSpeechCore

private enum WhistleError: LocalizedError {
    case invalid(String)
    var errorDescription: String? {
        switch self { case let .invalid(message): return message }
    }
}

private final class WhistleSession {
    let handle: OpaquePointer
    init(_ model: Data) throws {
        guard let handle = model.withUnsafeBytes({ bytes in
            vapor_whistle_create(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
        }) else { throw WhistleError.invalid("Could not load the bundled speech model.") }
        self.handle = handle
    }
    deinit { vapor_whistle_destroy(handle) }

    func decode(_ samples: UnsafeBufferPointer<Float>, wordTimings: Bool) throws -> SpeechSegmentTranscript {
        struct Transcript: Decodable {
            struct Word: Decodable {
                let word: String
                let start: Double
                let end: Double
                let probability: Float?
            }
            let text: String
            let language: String?
            let words: [Word]?
        }
        var json = Data(count: wordTimings ? 65536 : 32768)
        let length = json.withUnsafeMutableBytes { buffer in
            vapor_whistle_decode(handle, samples.baseAddress, samples.count, wordTimings ? 1 : 0,
                                 buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count)
        }
        guard length > 0 else { throw WhistleError.invalid("The bundled speech decoder could not finish this recording.") }
        let result = try JSONDecoder().decode(Transcript.self, from: json.prefix(Int(length)))
        guard wordTimings, let raw = result.words,
              !raw.isEmpty || result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return SpeechSegmentTranscript(text: result.text)
        }
        let words = raw.compactMap {
            SpokenWord(recognized: $0.word, startSeconds: $0.start, endSeconds: $0.end,
                       frames: samples.count, language: result.language, confidence: $0.probability)
        }
        return SpeechSegmentTranscript(text: result.text, words: words.count == raw.count ? words : nil)
    }
}

/// Local CPU speech inference using the bundled, ahead-of-time compiled Cactus runtime.
public actor BundledWhistle {
    public static let shared = BundledWhistle()
    private var loaded: WhistleSession?
    private var eviction: Task<Void, Never>?
    private static let digest = "b6e02f048568ac5d01a2042556c658061e699acbc0aa2a1439f52f3d461dffeb"

    public static var isAvailable: Bool {
        Bundle.module.url(forResource: "whistle", withExtension: "cact") != nil
    }

    private func scheduleEviction() {
        eviction = Task {
            do { try await Task.sleep(for: .seconds(150)) } catch { return }
            guard !Task.isCancelled else { return }
            loaded = nil
        }
    }

    private func load() throws -> WhistleSession {
        if let loaded { return loaded }
        guard let url = Bundle.module.url(forResource: "whistle", withExtension: "cact") else {
            throw WhistleError.invalid("Bundled speech weights are missing.")
        }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count == 16_919_407, SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == Self.digest else {
            throw WhistleError.invalid("Bundled speech weights failed verification.")
        }
        let session = try WhistleSession(data)
        loaded = session
        return session
    }

    public func transcribe(_ samples: [Float]) throws -> String {
        try recognize(samples, wordTimings: false).text
    }

    public func transcribe(segment samples: [Float]) throws -> SpeechSegmentTranscript {
        try recognize(samples, wordTimings: true)
    }

    private func recognize(_ samples: [Float], wordTimings: Bool) throws -> SpeechSegmentTranscript {
        guard samples.count <= 960_000, samples.allSatisfy(\.isFinite) else {
            throw WhistleError.invalid("Expected at most one minute of finite 16 kHz audio.")
        }
        guard samples.count >= 320 else { return SpeechSegmentTranscript(text: "", words: wordTimings ? [] : nil) }
        eviction?.cancel()
        defer { scheduleEviction() }
        let session = try load()
        var transcript: [Substring] = []
        var words: [SpokenWord]? = wordTimings ? [] : nil
        var previousEnd = 0
        var start = 0
        while start < samples.count {
            try Task.checkCancellation()
            let end = min(start + 480_000, samples.count)
            let result: SpeechSegmentTranscript
            do {
                result = try samples.withUnsafeBufferPointer { audio in
                    try session.decode(UnsafeBufferPointer(rebasing: audio[start..<end]), wordTimings: wordTimings)
                }
            } catch {
                loaded = nil
                throw error
            }
            if let previous = words, let segment = result.words {
                let offset = Int64(start / 16)
                let shifted = segment.map { word in
                    var absolute = word
                    absolute.startMs += offset
                    absolute.endMs += offset
                    return absolute
                }
                words = start == 0 ? shifted : OverlapMerge.merge(previous, shifted,
                    window: (offset, Int64(previousEnd / 16))).words
            } else {
                words = nil
            }
            let next = result.text.split(whereSeparator: \.isWhitespace)
            let limit = min(32, min(transcript.count, next.count))
            let overlap = (0...limit).reversed().first {
                transcript.suffix($0).map { $0.lowercased() } == next.prefix($0).map { $0.lowercased() }
            } ?? 0
            transcript.append(contentsOf: next.dropFirst(overlap))
            if end == samples.count { break }
            previousEnd = end
            start = end - 16_000
        }
        // Time alignment, when available, retains intentional repetitions at chunk boundaries.
        let text = previousEnd > 0 ? words?.map(\.text).joined(separator: " ") : nil
        return SpeechSegmentTranscript(text: text ?? transcript.joined(separator: " "), words: words)
    }
}
