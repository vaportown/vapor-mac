// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AVFoundation
import AVKit
import Darwin
import Foundation
import SwiftUI
import UniformTypeIdentifiers
import VaporMacCore

/// AVFoundation reads ranges of the selected file. The asset receives a private URL with no path on the host.
final class SelectedMediaSource: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    private let file: FileHandle
    private let path: String
    private let revision: ComposerAttachment.FileRevision
    private let contentType: String
    private let queue = DispatchQueue(label: "town.vapor.attachment-media")
    private let resource: URL
    let asset: AVURLAsset
    /// The non-Sendable AVFoundation request stays on the delegate's single queue.
    private struct PendingRead: @unchecked Sendable {
        let request: AVAssetResourceLoadingRequest
        let end: Int64
    }

    private init(file: FileHandle, path: String, revision: ComposerAttachment.FileRevision, type: UTType, ext: String) {
        self.file = file
        self.path = path
        self.revision = revision
        contentType = type.identifier
        resource = URL(string: "vapor-attachment://selection/" + UUID().uuidString + "." + ext)!
        asset = AVURLAsset(url: resource, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue,
            AVURLAssetShouldSupportAliasDataReferencesKey: false
        ])
        super.init()
        asset.resourceLoader.setDelegate(self, queue: queue)
    }

    static func open(handle: FileHandle, attachment: ComposerAttachment, type: UTType) -> SelectedMediaSource? {
        let ext = URL(fileURLWithPath: attachment.path).pathExtension.lowercased()
        guard let revision = attachment.fileRevision,
              let header = try? handle.read(upToCount: 12), header.count >= 12,
              isSupportedContainer(header, ext: ext) else { return nil }
        let fd = fcntl(handle.fileDescriptor, F_DUPFD_CLOEXEC, 0)
        guard fd >= 0 else { return nil }
        return SelectedMediaSource(file: FileHandle(fileDescriptor: fd, closeOnDealloc: true), path: attachment.path,
                                   revision: revision, type: type, ext: ext)
    }

    private static func isSupportedContainer(_ header: Data, ext: String) -> Bool {
        switch ext {
        case "mp4", "m4v", "mov", "m4a": return header[4..<8].elementsEqual("ftyp".utf8)
        case "wav": return header.starts(with: "RIFF".utf8) && header[8..<12].elementsEqual("WAVE".utf8)
        case "aif", "aiff", "aifc":
            return header.starts(with: "FORM".utf8)
                && (header[8..<12].elementsEqual("AIFF".utf8) || header[8..<12].elementsEqual("AIFC".utf8))
        case "caf": return header.starts(with: "caff".utf8)
        case "flac": return header.starts(with: "fLaC".utf8)
        case "mp3": return header.starts(with: "ID3".utf8) || (header[0] == 0xff && header[1] & 0xe0 == 0xe0)
        default: return false
        }
    }

    private var isCurrent: Bool {
        var info = stat()
        return fstat(file.fileDescriptor, &info) == 0
            && SelectedAttachmentPreview.revision(info) == revision && SelectedAttachmentPreview.revision(at: path) == revision
    }

    /// One bounded portion of a seek. pread leaves the shared descriptor's offset alone.
    func read(offset: Int64, upTo length: Int) throws -> Data {
        guard offset >= 0, offset <= revision.bytes, length >= 0, isCurrent else { throw CocoaError(.fileReadCorruptFile) }
        let length = min(length, 64 * 1024, Int(revision.bytes - offset))
        guard length > 0 else { return Data() }
        var bytes = Data(count: length)
        let count = bytes.withUnsafeMutableBytes { pread(file.fileDescriptor, $0.baseAddress, length, offset) }
        guard count > 0, isCurrent else { throw CocoaError(.fileReadCorruptFile) }
        return bytes.prefix(count)
    }

    func resourceLoader(_ loader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard request.request.url == resource, isCurrent else {
            request.finishLoading(with: CocoaError(.fileReadNoPermission))
            return true
        }
        if let info = request.contentInformationRequest {
            info.contentType = contentType
            info.contentLength = revision.bytes
            info.isByteRangeAccessSupported = true
        }
        guard let data = request.dataRequest else { request.finishLoading(); return true }
        let (end, overflow) = data.requestedOffset.addingReportingOverflow(Int64(data.requestedLength))
        guard data.requestedOffset >= 0, data.requestedLength >= 0, !overflow else {
            request.finishLoading(with: CocoaError(.fileReadCorruptFile))
            return true
        }
        serve(PendingRead(request: request, end: data.requestsAllDataToEndOfResource ? revision.bytes : min(end, revision.bytes)))
        return true
    }

    /// Yield between blocks so a seek or a dismissed sheet can cancel an outstanding request.
    private func serve(_ pending: PendingRead) {
        let request = pending.request
        guard !request.isCancelled, let data = request.dataRequest else { return }
        let offset = data.currentOffset
        guard offset >= data.requestedOffset, offset <= pending.end else { request.finishLoading(with: CocoaError(.fileReadCorruptFile)); return }
        guard offset < pending.end else { request.finishLoading(); return }
        do {
            let bytes = try read(offset: offset, upTo: Int(pending.end - offset))
            data.respond(with: bytes)
            queue.async { [weak self] in self?.serve(pending) }
        } catch {
            request.finishLoading(with: error)
        }
    }
}

struct SelectedMediaPlayer: View {
    let source: SelectedMediaSource
    @State private var player: AVPlayer?
    @State private var failed = false

    var body: some View {
        Group {
            if let player, let item = player.currentItem {
                VideoPlayer(player: player)
                    .accessibilityLabel("Attachment playback")
                    .onReceive(item.publisher(for: \.status)) { status in
                        if status == .failed { player.pause(); self.player = nil; failed = true }
                    }
            } else if failed {
                Text("This media could not be played. Check the file and choose it again.")
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: ObjectIdentifier(source)) {
            do {
                let playable = try await source.asset.load(.isPlayable)
                try Task.checkCancellation()
                guard playable else { failed = true; return }
                let item = AVPlayerItem(asset: source.asset)
                let preview = AVPlayer(playerItem: item)
                preview.allowsExternalPlayback = false
                player = preview
            } catch { if !Task.isCancelled { failed = true } }
        }
        .onDisappear {
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            player = nil
            source.asset.cancelLoading()
        }
    }
}
