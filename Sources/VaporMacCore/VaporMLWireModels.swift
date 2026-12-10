// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

// MARK: - `/v1/ml/*` Local Hardware-Accelerated Inference Wire Contracts

public struct MLTranscribeRequest: Codable, Equatable, Hashable, Sendable {
    /// Base64-encoded 16 kHz mono Float32 or PCM16 audio frames.
    public let pcmBase64: String
    public let sampleRateHz: Int
    public let partialPreview: Bool
    public let wordTimings: Bool?

    enum CodingKeys: String, CodingKey {
        case pcmBase64 = "pcm_base64"
        case sampleRateHz = "sample_rate_hz"
        case partialPreview = "partial_preview"
        case wordTimings = "word_timings"
    }

    public init(pcmBase64: String, sampleRateHz: Int = 16_000, partialPreview: Bool = false, wordTimings: Bool? = nil) {
        self.pcmBase64 = pcmBase64
        self.sampleRateHz = sampleRateHz
        self.partialPreview = partialPreview
        self.wordTimings = wordTimings
    }
}

public struct MLTranscribeResponse: Codable, Equatable, Hashable, Sendable {
    public let text: String
    public let isFinal: Bool
    public let modelId: String
    /// License attribution from the recognizer that produced this result.
    public let attribution: String?
    public let latencyMs: Double
    public let previewIsFinalQuality: Bool?
    public let words: [SpokenWord]?

    enum CodingKeys: String, CodingKey {
        case text, words
        case isFinal = "is_final"
        case modelId = "model_id"
        case attribution
        case latencyMs = "latency_ms"
        case previewIsFinalQuality = "preview_is_final_quality"
    }

    public init(
        text: String,
        isFinal: Bool,
        modelId: String,
        attribution: String? = nil,
        latencyMs: Double = 0,
        previewIsFinalQuality: Bool? = nil,
        words: [SpokenWord]? = nil
    ) {
        self.text = text
        self.isFinal = isFinal
        self.modelId = modelId
        self.attribution = attribution
        self.latencyMs = latencyMs
        self.previewIsFinalQuality = previewIsFinalQuality
        self.words = words
    }
}

public struct MLEmbedRequest: Codable, Equatable, Hashable, Sendable {
    public enum Purpose: String, Codable, Sendable { case query, document }
    /// One inline attachment for the text at inputIndex. The response keeps the input order.
    public struct Attachment: Codable, Equatable, Hashable, Sendable {
        public enum Format: String, Codable, Sendable {
            case image
            case pcm16Mono16kHz = "pcm_s16le_mono_16000"
        }
        public let inputIndex: Int
        public let format: Format
        public let data: Data

        enum CodingKeys: String, CodingKey {
            case inputIndex = "input_index"
            case format, data
        }

        public init(inputIndex: Int, format: Format, data: Data) {
            self.inputIndex = inputIndex
            self.format = format
            self.data = data
        }
    }

    public let purpose: Purpose?
    public let inputs: [String]
    public let dimensions: Int
    public let attachments: [Attachment]?

    public init(inputs: [String], dimensions: Int = 256, purpose: Purpose? = nil, attachments: [Attachment]? = nil) {
        self.purpose = purpose
        self.inputs = inputs
        self.dimensions = dimensions
        self.attachments = attachments
    }
}

public struct MLEmbeddingItem: Codable, Equatable, Hashable, Sendable {
    /// Matryoshka `256d int8` quantized vector.
    public let vecInt8: [Int8]
    /// 256-bit binary signature encoded as 64 lowercase hex characters (`32 bytes`).
    public let vecBitsHex: String

    enum CodingKeys: String, CodingKey {
        case vecInt8 = "vec_int8"
        case vecBitsHex = "vec_bits_hex"
    }

    public init(vecInt8: [Int8], vecBitsHex: String) {
        self.vecInt8 = vecInt8
        self.vecBitsHex = vecBitsHex
    }
}

public struct MLEmbedResponse: Codable, Equatable, Hashable, Sendable {
    public let modelId: String
    public let dimensions: Int
    /// Identifies the exact installed artifacts, retrieval formatting and vector encoding.
    /// Older workers and operator-provided loopback workers may omit provenance.
    public let generation: String?
    public let purpose: MLEmbedRequest.Purpose?
    public let embeddings: [MLEmbeddingItem]
    public let embeddedAttachmentIndices: [Int]?

    enum CodingKeys: String, CodingKey {
        case modelId = "model_id"
        case dimensions, generation, purpose
        case embeddings
        case embeddedAttachmentIndices = "embedded_attachment_indices"
    }

    public init(modelId: String, dimensions: Int = 256, embeddings: [MLEmbeddingItem], embeddedAttachmentIndices: [Int]? = nil,
                generation: String? = nil, purpose: MLEmbedRequest.Purpose? = nil) {
        self.modelId = modelId
        self.dimensions = dimensions
        self.generation = generation
        self.purpose = purpose
        self.embeddings = embeddings
        self.embeddedAttachmentIndices = embeddedAttachmentIndices
    }
}

/// Request payload for the Single-Pass Decision Router (`POST /v1/ml/decide`).
/// Evaluates calibrated candidate probabilities in a single prefill pass (zero output tokens).
public struct MLDecideRequest: Codable, Equatable, Hashable, Sendable {
    public let taskKind: String
    public let context: String
    public let candidates: [String]
    public let schema: [String: JSONValue]

    enum CodingKeys: String, CodingKey {
        case taskKind = "task_kind"
        case context
        case candidates
        case schema
    }

    public init(
        taskKind: String,
        context: String,
        candidates: [String],
        schema: [String: JSONValue] = [:]
    ) {
        self.taskKind = taskKind
        self.context = context
        self.candidates = candidates
        self.schema = schema
    }
}

/// Response payload for the Single-Pass Decision Router (`POST /v1/ml/decide`).
public struct MLDecideResponse: Codable, Equatable, Hashable, Sendable {
    public let selected: String
    public let probabilities: [String: Double]
    public let modelId: String
    public let latencyMs: Double
    public let needsEscalation: Bool?
    public let escalateProbability: Double?

    enum CodingKeys: String, CodingKey {
        case selected
        case probabilities
        case modelId = "model_id"
        case latencyMs = "latency_ms"
        case needsEscalation = "needs_escalation"
        case escalateProbability = "escalate_probability"
    }

    public init(
        selected: String,
        probabilities: [String: Double],
        modelId: String,
        latencyMs: Double,
        needsEscalation: Bool? = nil,
        escalateProbability: Double? = nil
    ) {
        self.selected = selected
        self.probabilities = probabilities
        self.modelId = modelId
        self.latencyMs = latencyMs
        self.needsEscalation = needsEscalation
        self.escalateProbability = escalateProbability
    }
}

public struct MLCompleteRequest: Codable, Equatable, Hashable, Sendable {
    public let systemPrompt: String?
    public let modelId: String?
    public let prompt: String
    public let maxTokens: Int
    public let temperature: Double

    enum CodingKeys: String, CodingKey {
        case systemPrompt = "system_prompt"
        case modelId = "model_id"
        case prompt
        case maxTokens = "max_tokens"
        case temperature
    }

    public init(
        systemPrompt: String? = nil,
        prompt: String,
        maxTokens: Int = 128,
        temperature: Double = 0.2,
        modelId: String? = nil
    ) {
        self.systemPrompt = systemPrompt
        self.modelId = modelId
        self.prompt = prompt
        self.maxTokens = maxTokens
        self.temperature = temperature
    }
}

public struct MLCompleteResponse: Codable, Equatable, Hashable, Sendable {
    public let text: String
    public let modelId: String
    public let latencyMs: Double

    enum CodingKeys: String, CodingKey {
        case text
        case modelId = "model_id"
        case latencyMs = "latency_ms"
    }

    public init(text: String, modelId: String, latencyMs: Double) {
        self.text = text
        self.modelId = modelId
        self.latencyMs = latencyMs
    }
}

public struct MLIconRequest: Codable, Equatable, Hashable, Sendable {
    public let seedKey: String
    public let prompt: String
    public let providerSlot: Int
    public let sizePx: Int

    enum CodingKeys: String, CodingKey {
        case seedKey = "seed_key"
        case prompt
        case providerSlot = "provider_slot"
        case sizePx = "size_px"
    }

    public init(seedKey: String, prompt: String, providerSlot: Int = 1, sizePx: Int = 128) {
        self.seedKey = seedKey
        self.prompt = prompt
        self.providerSlot = providerSlot
        self.sizePx = sizePx
    }
}

public struct MLIconResponse: Codable, Equatable, Hashable, Sendable {
    public let sha256: String
    public let pngBase64: String
    public let width: Int
    public let height: Int
    public let generator: String

    enum CodingKeys: String, CodingKey {
        case sha256
        case pngBase64 = "png_base64"
        case width
        case height
        case generator
    }

    public init(
        sha256: String,
        pngBase64: String,
        width: Int = 128,
        height: Int = 128,
        generator: String
    ) {
        self.sha256 = sha256
        self.pngBase64 = pngBase64
        self.width = width
        self.height = height
        self.generator = generator
    }
}

// MARK: - Per-User D1 + R2 Sync Wire Contracts (`/api/relay/v1/sync/*`)

public struct SyncMutationRecord: Codable, Equatable, Hashable, Sendable {
    public let localSeq: UInt64
    public let namespace: String
    public let tableName: String
    public let pk: String
    public let op: String
    public let hlc: String
    public let payload: [String: JSONValue]

    enum CodingKeys: String, CodingKey {
        case localSeq = "local_seq"
        case namespace
        case tableName = "table_name"
        case pk
        case op
        case hlc
        case payload
    }

    public init(
        localSeq: UInt64,
        namespace: String,
        tableName: String,
        pk: String,
        op: String,
        hlc: String,
        payload: [String: JSONValue]
    ) {
        self.localSeq = localSeq
        self.namespace = namespace
        self.tableName = tableName
        self.pk = pk
        self.op = op
        self.hlc = hlc
        self.payload = payload
    }
}

public struct SyncPushRequest: Codable, Equatable, Hashable, Sendable {
    public let deviceId: String
    public let mutations: [SyncMutationRecord]

    enum CodingKeys: String, CodingKey {
        case deviceId = "device_id"
        case mutations
    }

    public init(deviceId: String, mutations: [SyncMutationRecord]) {
        self.deviceId = deviceId
        self.mutations = mutations
    }
}

public struct SyncPushResponse: Codable, Equatable, Hashable, Sendable {
    public let ackedLocalSeq: UInt64
    public let serverSeq: UInt64

    enum CodingKeys: String, CodingKey {
        case ackedLocalSeq = "acked_local_seq"
        case serverSeq = "server_seq"
    }

    public init(ackedLocalSeq: UInt64, serverSeq: UInt64) {
        self.ackedLocalSeq = ackedLocalSeq
        self.serverSeq = serverSeq
    }
}

public struct SyncPullRequest: Codable, Equatable, Hashable, Sendable {
    public let sinceSeq: UInt64
    public let limit: Int

    enum CodingKeys: String, CodingKey {
        case sinceSeq = "since_seq"
        case limit
    }

    public init(sinceSeq: UInt64, limit: Int = 200) {
        self.sinceSeq = sinceSeq
        self.limit = limit
    }
}

public struct SyncDeltaFrame: Codable, Equatable, Hashable, Sendable {
    public let serverSeq: UInt64
    public let namespace: String
    public let tableName: String
    public let pk: String
    public let op: String
    public let hlc: String
    public let payload: [String: JSONValue]

    enum CodingKeys: String, CodingKey {
        case serverSeq = "server_seq"
        case namespace
        case tableName = "table_name"
        case pk
        case op
        case hlc
        case payload
    }

    public init(
        serverSeq: UInt64,
        namespace: String,
        tableName: String,
        pk: String,
        op: String,
        hlc: String,
        payload: [String: JSONValue]
    ) {
        self.serverSeq = serverSeq
        self.namespace = namespace
        self.tableName = tableName
        self.pk = pk
        self.op = op
        self.hlc = hlc
        self.payload = payload
    }
}

public struct SyncPullResponse: Codable, Equatable, Hashable, Sendable {
    public let frames: [SyncDeltaFrame]
    public let headSeq: UInt64
    public let hasMore: Bool

    enum CodingKeys: String, CodingKey {
        case frames
        case headSeq = "head_seq"
        case hasMore = "has_more"
    }

    public init(frames: [SyncDeltaFrame], headSeq: UInt64, hasMore: Bool) {
        self.frames = frames
        self.headSeq = headSeq
        self.hasMore = hasMore
    }
}

public struct SyncQuotaStatus: Codable, Equatable, Hashable, Sendable {
    public let d1BytesUsed: UInt64
    public let d1BytesCap: UInt64
    public let r2BytesUsed: UInt64
    public let r2BytesCap: UInt64
    public let monthlyWriteOpsUsed: UInt64
    public let monthlyWriteOpsCap: UInt64

    enum CodingKeys: String, CodingKey {
        case d1BytesUsed = "d1_bytes_used"
        case d1BytesCap = "d1_bytes_cap"
        case r2BytesUsed = "r2_bytes_used"
        case r2BytesCap = "r2_bytes_cap"
        case monthlyWriteOpsUsed = "monthly_write_ops_used"
        case monthlyWriteOpsCap = "monthly_write_ops_cap"
    }

    public init(
        d1BytesUsed: UInt64,
        d1BytesCap: UInt64 = 500 * 1_024 * 1_024,
        r2BytesUsed: UInt64,
        r2BytesCap: UInt64 = 10 * 1_024 * 1_024 * 1_024,
        monthlyWriteOpsUsed: UInt64,
        monthlyWriteOpsCap: UInt64 = 500_000
    ) {
        self.d1BytesUsed = d1BytesUsed
        self.d1BytesCap = d1BytesCap
        self.r2BytesUsed = r2BytesUsed
        self.r2BytesCap = r2BytesCap
        self.monthlyWriteOpsUsed = monthlyWriteOpsUsed
        self.monthlyWriteOpsCap = monthlyWriteOpsCap
    }
}
