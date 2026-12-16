// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CoreGraphics
import Darwin
import Foundation
import VaporPDFWire

typealias SelectedPDFPreview = PDFPage

/// spec[ref session.attachment.verified]
extension PDFPage {
    private static let slots = DispatchSemaphore(value: 2)
    private static let sandbox = """
        (version 1)
        (deny default)
        (import "system.sb")
        (deny network* file-write*)
        (allow process-exec (literal (param "PROGRAM")))
        (allow sysctl-read)
        (allow file-read* file-map-executable (subpath "/System") (subpath "/usr/lib") (subpath "/Library/Apple/System")
               (subpath (param "BUNDLE")) (literal "/dev/null") (literal "/dev/random") (literal "/dev/urandom"))
        (allow signal (target self))
        (allow mach-lookup (global-name "com.apple.FontObjectsServer") (global-name "com.apple.fonts")
               (global-name "com.apple.system.logger"))
        """

    /// macOS does not enforce RLIMIT_AS for this decoder. Sample the child's
    /// physical footprint and its high-water mark, including Core Graphics allocations.
    private static func peakFootprint(_ pid: pid_t) -> UInt64? {
        var usage = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return result == 0 ? max(usage.ri_phys_footprint, usage.ri_lifetime_max_phys_footprint) : nil
    }

    static func read(handle: FileHandle, size: Size, executable: PDFRenderer?,
                     footprintLimit: UInt64 = 192 * 1024 * 1024, timeout: Duration = .seconds(4),
                     didLaunch: (@Sendable (pid_t) -> Void)? = nil) -> CGImage? {
        withExtendedLifetime(handle) {
            render(source: .file(handle.fileDescriptor), size: size, executable: executable,
                   footprintLimit: footprintLimit, timeout: timeout, didLaunch: didLaunch)
        }
    }

    // spec[impl session.timeline.not-stored]
    static func read(data: Data, size: Size, executable: PDFRenderer?) -> CGImage? {
        guard data.count <= byteLimit, data.starts(with: "%PDF-".utf8) else { return nil }
        return render(source: .memory(data), size: size, executable: executable,
                      footprintLimit: 192 * 1024 * 1024, timeout: .seconds(4), didLaunch: nil)
    }

    private enum DocumentSource { case file(Int32), memory(Data) }

    private static func render(source: DocumentSource, size: Size, executable: PDFRenderer?,
                               footprintLimit: UInt64, timeout: Duration,
                               didLaunch: (@Sendable (pid_t) -> Void)?) -> CGImage? {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while slots.wait(timeout: .now() + .milliseconds(25)) != .success {
            if Task.isCancelled || clock.now >= deadline { return nil }
        }
        defer { slots.signal() }
        guard !Task.isCancelled, let renderer = executable ?? PDFRenderer.installed,
              let (program, requirement) = renderer.prepare(), !Task.isCancelled, clock.now < deadline else { return nil }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        let directory = (program as NSString).deletingLastPathComponent as NSString
        let bundle = directory.lastPathComponent == "MacOS" ? directory.deletingLastPathComponent : directory as String
        child.arguments = ["-D", "PROGRAM=" + program, "-D", "BUNDLE=" + bundle,
                           "-p", sandbox, program, launchFlag, size.rawValue]
        child.environment = [:]
        child.currentDirectoryURL = URL(fileURLWithPath: "/")
        let input = Pipe()
        child.standardInput = input
        let writer = input.fileHandleForWriting
        guard fcntl(writer.fileDescriptor, F_SETFL, O_NONBLOCK) == 0,
              fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { return nil }
        let output = Pipe()
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        do { try child.run() } catch { return nil }
        didLaunch?(child.processIdentifier)
        defer {
            if child.isRunning { kill(child.processIdentifier, SIGKILL) }
            child.waitUntilExit()
        }
        let fd = output.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return nil }
        let limit = 8 + size.pixels * size.pixels * 4
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        var authorized = false
        var stream = DocumentStream(source: source, destination: writer)
        var nextSample = clock.now
        while !Task.isCancelled && clock.now < deadline {
            if clock.now >= nextSample {
                if let bytes = peakFootprint(child.processIdentifier) {
                    guard bytes <= footprintLimit else { return nil }
                } else if child.isRunning { return nil }
                nextSample = clock.now + .milliseconds(20)
            }
            if authorized && !stream.finished {
                guard stream.advance(&chunk) else { return nil }
                continue
            }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if poll(&descriptor, 1, 20) <= 0 { continue }
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                return nil
            }
            if !authorized {
                guard count == 1, chunk[0] == ready, PDFRenderer.accepts(child.processIdentifier, requirement: requirement) else { return nil }
                authorized = true
                continue
            }
            if count == 0 { return image(data: data, size: size) }
            guard data.count <= limit - count else { return nil }
            data.append(contentsOf: chunk.prefix(count))
        }
        return nil
    }

    // Alternate a bounded read with a nonblocking write. Each step returns to
    // the deadline, cancellation, and footprint checks. The worker never gets
    // the selected descriptor or its path.
    private struct DocumentStream {
        let source: DocumentSource
        let destination: FileHandle
        var finished = false
        var total = 0
        var length = 0
        var sent = 0

        mutating func advance(_ buffer: inout [UInt8]) -> Bool {
            let reading = sent == length
            let fd: Int32
            switch source {
            case .file(let input):
                fd = reading ? input : destination.fileDescriptor
            case .memory(let data):
                if reading {
                    let size = min(buffer.count, data.count - total)
                    if size == 0 {
                        do { try destination.close() } catch { return false }
                        finished = true
                        return true
                    }
                    let start = data.startIndex + total
                    data.copyBytes(to: &buffer, from: start..<(start + size))
                    total += size
                    length = size
                    sent = 0
                    return true
                }
                fd = destination.fileDescriptor
            }
            var descriptor = pollfd(fd: fd, events: Int16(reading ? POLLIN : POLLOUT), revents: 0)
            let result = poll(&descriptor, 1, 20)
            if result <= 0 { return result == 0 || errno == EINTR }
            if reading {
                let count = Darwin.read(fd, &buffer, min(buffer.count, byteLimit + 1 - total))
                if count < 0 { return errno == EINTR || errno == EAGAIN }
                total += count
                guard total <= byteLimit else { return false }
                if count == 0 {
                    do { try destination.close() } catch { return false }
                    finished = true
                }
                length = count
                sent = 0
            } else {
                let count = buffer.withUnsafeBytes { Darwin.write(fd, $0.baseAddress?.advanced(by: sent), length - sent) }
                if count < 0 { return errno == EINTR || errno == EAGAIN }
                sent += count
            }
            return true
        }
    }

    private static func image(data: Data, size: Size) -> CGImage? {
        guard data.count >= 8 else { return nil }
        func dimension(_ start: Int) -> Int {
            data[start..<(start + 4)].reduce(0) { ($0 << 8) | Int($1) }
        }
        let width = dimension(0), height = dimension(4)
        guard (1...size.pixels).contains(width), (1...size.pixels).contains(height),
              data.count == 8 + width * height * 4,
              let pixels = CGDataProvider(data: data.dropFirst(8) as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 4 * width,
                       space: space, bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: pixels, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
