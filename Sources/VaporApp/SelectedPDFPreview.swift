// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CoreGraphics
import Darwin
import Foundation

/// spec[ref session.attachment.verified]
/// Only page one crosses the process boundary, as two big-endian UInt32 dimensions
/// and fixed-layout RGBA pixels. The decoder receives the selected file descriptor,
/// never a URL, a password, or a host connection.
enum SelectedPDFPreview {
    static let byteLimit = 8 * 1024 * 1024
    enum Size: String {
        case compact, regular
        var pixels: Int { self == .compact ? 640 : 1280 }
    }
    static let launchFlag = "--render-local-pdf-page"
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

    /// Invoked before creating NSApplication or initializing the main app.
    static func drawFirstPage(size: Size) -> Bool {
        // The parent also enforces the deadline while reading, including launch time.
        alarm(4)
        guard let bytes = try? FileHandle.standardInput.read(upToCount: byteLimit + 1),
              (5...byteLimit).contains(bytes.count), bytes.starts(with: "%PDF-".utf8),
              let source = CGDataProvider(data: bytes as CFData), let document = CGPDFDocument(source),
              !document.isEncrypted, let page = document.page(at: 1) else { return false }
        let box = page.getBoxRect(.cropBox)
        let angle = page.rotationAngle % 360
        guard [0, 90, 180, 270, -90, -180, -270].contains(angle),
              [box.minX, box.minY, box.maxX, box.maxY].allSatisfy({ $0.isFinite && abs($0) <= 1_000_000 }),
              (0.25...32_768).contains(box.width), (0.25...32_768).contains(box.height) else { return false }
        let rotated = abs(angle) % 180 == 90
        let width = rotated ? box.height : box.width
        let height = rotated ? box.width : box.height
        let maxSide = max(width, height)
        let pixelWidth = max(1, Int((width / maxSide * CGFloat(size.pixels)).rounded()))
        let pixelHeight = max(1, Int((height / maxSide * CGFloat(size.pixels)).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: pixelWidth, height: pixelHeight, bitsPerComponent: 8, bytesPerRow: pixelWidth * 4,
                                      space: space, bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return false }
        let bounds = CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(bounds)
        // Quartz centers small pages at their natural size. Scale the rotated
        // page space explicitly so both compact and Retina previews fill the thumbnail.
        context.scaleBy(x: CGFloat(pixelWidth) / width, y: CGFloat(pixelHeight) / height)
        context.concatenate(page.getDrawingTransform(.cropBox, rect: CGRect(x: 0, y: 0, width: width, height: height),
                                                     rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(page)
        guard let pixels = context.data else { return false }
        do {
            let header = [UInt32(pixelWidth).bigEndian, UInt32(pixelHeight).bigEndian].withUnsafeBytes { Data($0) }
            try FileHandle.standardOutput.write(contentsOf: header)
            try withExtendedLifetime(context) {
                try FileHandle.standardOutput.write(contentsOf: Data(bytesNoCopy: pixels, count: pixelWidth * pixelHeight * 4, deallocator: .none))
            }
            return true
        } catch { return false }
    }

    /// macOS does not enforce RLIMIT_AS for this decoder. Sample the child's
    /// physical footprint and its high-water mark, including Core Graphics allocations.
    private static func peakFootprint(_ pid: pid_t) -> UInt64? {
        var usage = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return result == 0 ? max(usage.ri_phys_footprint, usage.ri_lifetime_max_phys_footprint) : nil
    }

    static func read(handle: FileHandle, size: Size, executable: URL,
                     footprintLimit: UInt64 = 192 * 1024 * 1024, timeout: Duration = .seconds(4),
                     didLaunch: (@Sendable (pid_t) -> Void)? = nil) -> CGImage? {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while slots.wait(timeout: .now() + .milliseconds(25)) != .success {
            if Task.isCancelled || clock.now >= deadline { return nil }
        }
        defer { slots.signal() }
        guard !Task.isCancelled, clock.now < deadline else { return nil }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        // Seatbelt matches the kernel path. Foundation can shorten /private/tmp to /tmp.
        guard let resolved = realpath(executable.path, nil) else { return nil }
        let program = String(cString: resolved)
        free(resolved)
        let directory = (program as NSString).deletingLastPathComponent as NSString
        let bundle = directory.lastPathComponent == "MacOS" ? directory.deletingLastPathComponent : directory as String
        child.arguments = ["-D", "PROGRAM=" + program, "-D", "BUNDLE=" + bundle,
                           "-p", sandbox, program, launchFlag, size.rawValue]
        child.environment = [:]
        child.currentDirectoryURL = URL(fileURLWithPath: "/")
        child.standardInput = handle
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
        var nextSample = clock.now
        while !Task.isCancelled && clock.now < deadline {
            if clock.now >= nextSample {
                if let bytes = peakFootprint(child.processIdentifier) {
                    guard bytes <= footprintLimit else { return nil }
                } else if child.isRunning { return nil }
                nextSample = clock.now + .milliseconds(20)
            }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if poll(&descriptor, 1, 20) <= 0 { continue }
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                return nil
            }
            if count == 0 { return image(data: data, size: size) }
            guard data.count <= limit - count else { return nil }
            data.append(contentsOf: chunk.prefix(count))
        }
        return nil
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
