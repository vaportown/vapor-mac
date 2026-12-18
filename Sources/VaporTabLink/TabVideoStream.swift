// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if compiler(>=6.2) && canImport(VideoToolbox)
import Foundation
import VideoToolbox

/// Decoder for one origin in one already authorized Browser view. The peer
/// supplies complete pictures in order. A gap requires a new keyframe.
/// The viewer closes this decoder and clears its image when the visit ends.
/// Decoding never creates a visit or grants permission to send input.
// spec[ref view.browser.embedded]
actor TabVideoStream {
    private let origin: String
    private var revision: UInt64 = 0
    private var decoder: Decoder?
    private var pending: AsyncStream<CGImage>.Continuation?
    private var closed = false

    init(origin: String) throws {
        guard TabFrame.validOrigin(origin) else { throw TabLinkError.invalid }
        self.origin = origin
    }

    func close() {
        closed = true
        pending?.finish()
        decoder = nil
    }

    func receive(_ bytes: Data, revision next: UInt64) async throws -> TabImage {
        guard !closed else { throw TabLinkError.expired }
        guard pending == nil, next > revision else { throw TabLinkError.invalid }
        let continuous = next - revision == 1
        revision = next
        do {
            try Task.checkCancellation()
            let unit = try TabVideoAccessUnit(bytes)
            if let parameters = unit.parameters {
                decoder = try Decoder(sps: parameters.sps, pps: parameters.pps)
            } else if !continuous {
                throw TabLinkError.invalid
            }
            guard let decoder else { throw TabLinkError.invalid }
            let (stream, output) = AsyncStream<CGImage>.makeStream(bufferingPolicy: .bufferingOldest(1))
            pending = output
            defer {
                output.finish()
                pending = nil
            }
            try decoder.submit(unit.sample, output: output)
            let deadline = Task {
                try await Task.sleep(for: .seconds(2))
                output.finish()
            }
            defer { deadline.cancel() }
            var iterator = stream.makeAsyncIterator()
            let pixels = await iterator.next()
            guard !closed else { throw TabLinkError.expired }
            try Task.checkCancellation()
            guard let pixels else { throw TabLinkError.unavailable }
            return TabImage(decodedVideo: pixels, origin: origin, revision: next)
        } catch {
            decoder = nil
            throw error
        }
    }
}

/// Accessed only on the stream's executor. The callback owns its output slot
/// and cannot publish into a later session, even after cancellation.
private final class Decoder {
    private let format: CMVideoFormatDescription
    private let session: VTDecompressionSession
    private var time: Int64 = 0

    init(sps: Data, pps: Data) throws {
        var description: CMVideoFormatDescription?
        let status = sps.withUnsafeBytes { sequence in
            pps.withUnsafeBytes { picture in
                CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil, parameterSetCount: 2,
                    parameterSetPointers: [sequence.bindMemory(to: UInt8.self).baseAddress!,
                                           picture.bindMemory(to: UInt8.self).baseAddress!],
                    parameterSetSizes: [sequence.count, picture.count], nalUnitHeaderLength: 4,
                    formatDescriptionOut: &description)
            }
        }
        guard status == noErr, let description else { throw TabLinkError.invalid }
        let size = CMVideoFormatDescriptionGetDimensions(description)
        guard (1...4096).contains(size.width), (1...4096).contains(size.height),
              size.width * size.height <= 8_388_608 else { throw TabLinkError.invalid }
        format = description
        let attributes = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA] as CFDictionary
        var created: VTDecompressionSession?
        let result = VTDecompressionSessionCreate(allocator: nil, formatDescription: description,
                                                  decoderSpecification: nil, imageBufferAttributes: attributes,
                                                  outputCallback: nil, decompressionSessionOut: &created)
        guard result == noErr, let created else { throw TabLinkError.unavailable }
        session = created
    }

    deinit { VTDecompressionSessionInvalidate(session) }

    func submit(_ sample: Data, output: AsyncStream<CGImage>.Continuation) throws {
        var block: CMBlockBuffer?
        var size = sample.count
        let allocated = CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: size, blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil, offsetToData: 0, dataLength: size, flags: 0, blockBufferOut: &block)
        guard allocated == noErr, let block else { throw TabLinkError.unavailable }
        let copied = sample.withUnsafeBytes { buffer in
            CMBlockBufferReplaceDataBytes(with: buffer.baseAddress!, blockBuffer: block,
                                          offsetIntoDestination: 0, dataLength: size)
        }
        guard copied == noErr else { throw TabLinkError.unavailable }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 60),
                                        presentationTimeStamp: CMTime(value: time, timescale: 60),
                                        decodeTimeStamp: .invalid)
        time += 1
        var packet: CMSampleBuffer?
        let made = CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format,
                                             sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                             sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &packet)
        guard made == noErr, let packet else { throw TabLinkError.invalid }
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: packet,
                                                        flags: [._EnableAsynchronousDecompression], infoFlagsOut: nil) {
            result, _, buffer, _, _ in
            defer { output.finish() }
            guard result == noErr, let buffer,
                  CVPixelBufferGetWidth(buffer) == dimensions.width,
                  CVPixelBufferGetHeight(buffer) == dimensions.height,
                  CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else { return }
            var image: CGImage?
            guard VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image) == noErr,
                  let image else { return }
            output.yield(image)
        }
        guard status == noErr else { throw TabLinkError.unavailable }
    }
}
#endif
