// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// Severity level for structured `FlightRecorder` telemetry events.
public enum FlightLevel: String, Codable, Equatable, Hashable, Sendable {
    case debug
    case info
    case warn
    case error
}

/// Single structured diagnostic event recorded by the Vapor menu bar app.
public struct FlightEvent: Codable, Equatable, Hashable, Sendable {
    public let ts: UInt64
    public let level: FlightLevel
    public let event: String
    public let detail: String?
    public let ms: Int?

    public init(
        ts: UInt64,
        level: FlightLevel,
        event: String,
        detail: String? = nil,
        ms: Int? = nil
    ) {
        self.ts = ts
        self.level = level
        self.event = event
        self.detail = detail
        self.ms = ms
    }
}

/// Point-in-time diagnostics dump written on `SIGUSR1` or copied from Settings.
public struct DiagnosticsSnapshot: Codable, Equatable, Sendable {
    public let version: String
    public let buildNumber: String
    public let capturedAtSecs: UInt64
    public let daemonURL: String
    public let browserURL: String
    public let connectionState: String
    public let accountCount: Int
    public let readyAccountCount: Int
    public let activeTaskCount: Int
    public let totalTaskCount: Int
    public let browserSummary: String
    public let errorMessage: String?
    public let daemonVersion: String?
    public let bundlePath: String?
    public let isTranslocatedOrDMG: Bool?
    public let currentPage: String?
    public let isPopoverOpen: Bool?
    public let isBusy: Bool?
    public let localDaemonPath: String?
    public let localBrowserPath: String?
    public let localClaudeResetPath: String?
    public let claudeResetManifestStatus: String?
    public let browserManifestStatus: String?
    public let activeNoticeTone: String?
    public let activeNoticeActions: [String]?
    public let recentEvents: [FlightEvent]

    public init(
        version: String = VaporMacVersion.current,
        buildNumber: String = VaporMacVersion.buildNumber,
        capturedAtSecs: UInt64,
        daemonURL: String,
        browserURL: String,
        connectionState: String,
        accountCount: Int,
        readyAccountCount: Int,
        activeTaskCount: Int,
        totalTaskCount: Int,
        browserSummary: String,
        errorMessage: String?,
        daemonVersion: String? = nil,
        bundlePath: String? = nil,
        isTranslocatedOrDMG: Bool? = nil,
        currentPage: String? = nil,
        isPopoverOpen: Bool? = nil,
        isBusy: Bool? = nil,
        localDaemonPath: String? = nil,
        localBrowserPath: String? = nil,
        localClaudeResetPath: String? = nil,
        claudeResetManifestStatus: String? = nil,
        browserManifestStatus: String? = nil,
        activeNoticeTone: String? = nil,
        activeNoticeActions: [String]? = nil,
        recentEvents: [FlightEvent]
    ) {
        self.version = version
        self.buildNumber = buildNumber
        self.capturedAtSecs = capturedAtSecs
        self.daemonURL = daemonURL
        self.browserURL = browserURL
        self.connectionState = connectionState
        self.accountCount = accountCount
        self.readyAccountCount = readyAccountCount
        self.activeTaskCount = activeTaskCount
        self.totalTaskCount = totalTaskCount
        self.browserSummary = browserSummary
        self.errorMessage = errorMessage
        self.daemonVersion = daemonVersion
        self.bundlePath = bundlePath
        self.isTranslocatedOrDMG = isTranslocatedOrDMG
        self.currentPage = currentPage
        self.isPopoverOpen = isPopoverOpen
        self.isBusy = isBusy
        self.localDaemonPath = localDaemonPath
        self.localBrowserPath = localBrowserPath
        self.localClaudeResetPath = localClaudeResetPath
        self.claudeResetManifestStatus = claudeResetManifestStatus
        self.browserManifestStatus = browserManifestStatus
        self.activeNoticeTone = activeNoticeTone
        self.activeNoticeActions = activeNoticeActions
        self.recentEvents = recentEvents
    }

    /// Encodes the snapshot as deterministic pretty-printed JSON.
    public func prettyJSONData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }
}

/// Thread-safe in-memory ring buffer and optional JSONL flight recorder.
public final class FlightRecorder: @unchecked Sendable {
    public static let defaultMaxEvents = 200
    public static let defaultMaxFileBytes: UInt64 = 2 * 1024 * 1024

    public let maxEvents: Int
    public let maxFileBytes: UInt64
    public let logFileURL: URL?

    private let lock = NSLock()
    private var buffer: [FlightEvent] = []
    private let encoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return enc
    }()

    public init(
        logFileURL: URL? = nil,
        maxEvents: Int = FlightRecorder.defaultMaxEvents,
        maxFileBytes: UInt64 = FlightRecorder.defaultMaxFileBytes
    ) {
        self.logFileURL = logFileURL
        self.maxEvents = max(1, maxEvents)
        self.maxFileBytes = max(1, maxFileBytes)
    }

    public static func defaultLogFileURL(homeDirectory: String? = nil) -> URL {
        #if os(iOS)
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("vapor-ios.jsonl")
        #else
        let home = homeDirectory ?? NSHomeDirectory()
        return URL(fileURLWithPath: home)
            .appendingPathComponent("Library/Logs/vapor-mac.jsonl")
        #endif
    }

    public static func defaultStateFileURL(homeDirectory: String? = nil) -> URL {
        #if os(iOS)
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("vapor-ios-state.json")
        #else
        let home = homeDirectory ?? NSHomeDirectory()
        return URL(fileURLWithPath: home)
            .appendingPathComponent("Library/Logs/vapor-mac-state.json")
        #endif
    }

    @discardableResult
    public func record(
        level: FlightLevel = .info,
        event: String,
        detail: String? = nil,
        ms: Int? = nil,
        nowSecs: UInt64? = nil
    ) -> FlightEvent {
        let ts = nowSecs ?? UInt64(Date().timeIntervalSince1970)
        let entry = FlightEvent(ts: ts, level: level, event: event, detail: detail, ms: ms)

        lock.lock()
        defer { lock.unlock() }

        buffer.append(entry)
        if buffer.count > maxEvents {
            buffer.removeFirst(buffer.count - maxEvents)
        }

        if let logFileURL {
            appendJSONLLocked(entry, to: logFileURL)
        }

        return entry
    }

    public func recent(limit: Int = FlightRecorder.defaultMaxEvents) -> [FlightEvent] {
        guard limit > 0 else { return [] }
        lock.lock()
        defer { lock.unlock() }
        if buffer.count <= limit {
            return buffer
        }
        return Array(buffer.suffix(limit))
    }

    private func appendJSONLLocked(_ entry: FlightEvent, to url: URL) {
        guard var line = try? encoder.encode(entry) else { return }
        line.append(0x0A) // '\n'

        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        if fm.fileExists(atPath: url.path) {
            if let attrs = try? fm.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? UInt64,
               size + UInt64(line.count) > maxFileBytes {
                // Keep the previous file as `<name>.1` rather than losing the history that
                // led up to a problem; at most two files of `maxFileBytes` each.
                let previous = url.appendingPathExtension("1")
                try? fm.removeItem(at: previous)
                if (try? fm.moveItem(at: url, to: previous)) == nil {
                    try? Data().write(to: url, options: .atomic)
                }
            }
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: line)
                return
            }
        }

        try? line.write(to: url, options: .atomic)
    }
}
