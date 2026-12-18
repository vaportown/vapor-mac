// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AVFoundation
import Darwin
import Foundation
import UniformTypeIdentifiers
import VaporMacCore

package extension ComposerAttachment.FileRevision {
    static func read(at path: String) -> Self? {
        var info = stat()
        guard fstatat(AT_FDCWD, path, &info, 0) == 0 else { return nil }
        return read(info)
    }

    static func read(_ info: stat) -> Self? {
        guard info.st_mode & S_IFMT == S_IFREG else { return nil }
        return .init(device: Int64(info.st_dev), inode: info.st_ino, bytes: info.st_size,
                     modifiedSeconds: Int64(info.st_mtimespec.tv_sec), modifiedNanoseconds: Int64(info.st_mtimespec.tv_nsec))
    }
}

/// AVFoundation reads ranges of the selected file. The asset receives a private URL with no path on the host.
package final class SelectedMediaSource: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    private let file: FileHandle
    private let path: String?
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

    private init(file: FileHandle, path: String?, revision: ComposerAttachment.FileRevision, type: UTType, ext: String) {
        self.file = file
        self.path = path
        self.revision = revision
        contentType = type.identifier
        resource = URL(string: "vapor-attachment://selection/" + UUID().uuidString + "." + ext)!
        var options: [String: Any] = [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue]
        #if os(macOS)
        options[AVURLAssetShouldSupportAliasDataReferencesKey] = false
        #endif
        asset = AVURLAsset(url: resource, options: options)
        super.init()
        asset.resourceLoader.setDelegate(self, queue: queue)
    }

    /// Snapshot the one file chosen in Files. The coordinator unlinks the snapshot when
    /// the block returns. The descriptor can serve seeks in the background without
    /// blocking the provider, keeping a copy, or needing access to the original again.
    /// spec[ref files.definition.explicit-act]
    static func openSelection(_ url: URL) -> SelectedMediaSource? {
        guard url.isFileURL, !Task.isCancelled else { return nil }
        let ext = url.pathExtension.lowercased()
        var info = stat()
        guard let type = UTType(filenameExtension: ext),
              type.conforms(to: .audio) || type.conforms(to: .movie),
              lstat(url.path, &info) == 0, let selected = ComposerAttachment.FileRevision.read(info) else { return nil }

        var selection: SelectedMediaSource?
        var error: NSError?
        // .forUploading is Foundation's read-only temporary snapshot option. Nothing leaves the device.
        NSFileCoordinator().coordinate(readingItemAt: url, options: .forUploading, error: &error) { file in
            guard !Task.isCancelled, file.isFileURL else { return }
            let descriptor = Darwin.open(file.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
            guard descriptor >= 0 else { return }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? handle.close() }
            var snapshot = stat()
            guard fstat(descriptor, &snapshot) == 0, let revision = ComposerAttachment.FileRevision.read(snapshot),
                  revision.bytes == selected.bytes,
                  lstat(url.path, &info) == 0, ComposerAttachment.FileRevision.read(info) == selected else { return }
            selection = open(handle: handle, path: nil, revision: revision, type: type, ext: ext)
        }
        return error == nil ? selection : nil
    }

    package static func open(handle: FileHandle, attachment: ComposerAttachment, type: UTType) -> SelectedMediaSource? {
        guard let revision = attachment.fileRevision else { return nil }
        return open(handle: handle, path: attachment.path, revision: revision, type: type,
                    ext: URL(fileURLWithPath: attachment.path).pathExtension.lowercased())
    }

    private static func open(handle: FileHandle, path: String?, revision: ComposerAttachment.FileRevision,
                             type: UTType, ext: String) -> SelectedMediaSource? {
        guard let header = try? handle.read(upToCount: 12), header.count >= 12,
              isSupportedContainer(header, ext: ext) else { return nil }
        let fd = fcntl(handle.fileDescriptor, F_DUPFD_CLOEXEC, 0)
        guard fd >= 0 else { return nil }
        return SelectedMediaSource(file: FileHandle(fileDescriptor: fd, closeOnDealloc: true), path: path,
                                   revision: revision, type: type, ext: ext)
    }

    #if os(macOS)
    package static func openVerifiedMedia(_ data: Data, ext: String) -> SelectedMediaSource? {
        guard data.count <= PanelFile.mediaLimit else { return nil }
        return snapshot(data, ext: ext)
    }
    #endif

    static func openMusic(_ data: Data) -> SelectedMediaSource? {
        guard MusicProject.isWAV(data) else { return nil }
        return snapshot(data, ext: "wav")
    }

    /// tmpfile creates an anonymous regular file. The loader owns a duplicate
    /// descriptor until the person closes the preview, without a path to reopen.
    private static func snapshot(_ data: Data, ext: String) -> SelectedMediaSource? {
        guard !Task.isCancelled, ["wav", "m4a", "mp4", "m4v", "mp3", "mov", "caf", "flac"].contains(ext),
              let type = UTType(filenameExtension: ext), type.conforms(to: .movie) || type.conforms(to: .audio),
              let file = tmpfile() else { return nil }
        defer { fclose(file) }
        let fd = fileno(file)
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        var info = stat()
        do {
            try handle.write(contentsOf: data)
            try handle.seek(toOffset: 0)
            guard !Task.isCancelled, fstat(fd, &info) == 0, info.st_size == data.count,
                  let revision = ComposerAttachment.FileRevision.read(info) else { return nil }
            return open(handle: handle, path: nil, revision: revision, type: type, ext: ext)
        } catch { return nil }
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
        guard fstat(file.fileDescriptor, &info) == 0, ComposerAttachment.FileRevision.read(info) == revision else { return false }
        if let path { return ComposerAttachment.FileRevision.read(at: path) == revision }
        return true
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

    package func resourceLoader(_ loader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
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
