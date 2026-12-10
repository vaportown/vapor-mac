// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// Turns the crash and hang reports MetricKit delivers on the next launch, and the marker an
/// uncaught Objective-C exception leaves behind, into scrubbed `$exception` events.
/// Pure Foundation so the conversion is tested on Linux.
public enum CrashReport {
    /// Frames from the attributed (crashed) thread of an `MXCallStackTree` JSON document,
    /// innermost first. Each frame keeps its binary's name and text offset, never a path.
    public static func frames(callStackTreeJSON data: Data, appModules: Set<String>) -> [TelemetryStackFrame] {
        guard let tree = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let stacks = tree["callStacks"] as? [[String: Any]], !stacks.isEmpty else { return [] }
        let thread = stacks.first { ($0["threadAttributed"] as? Bool) == true } ?? stacks[0]
        guard var frame = (thread["callStackRootFrames"] as? [[String: Any]])?.first else { return [] }
        var frames: [TelemetryStackFrame] = []
        while frames.count < 64 {
            let name = (frame["binaryName"] as? String).map(TelemetryScrubber.moduleName)
            let offset = unsigned(frame["offsetIntoBinaryTextSegment"])
            frames.append(TelemetryStackFrame(
                module: name, function: nil, offset: offset,
                binaryUUID: (frame["binaryUUID"] as? String).flatMap(uuid),
                inApp: name.map(appModules.contains) ?? false))
            guard let next = (frame["subFrames"] as? [[String: Any]])?.first else { break }
            frame = next
        }
        return frames
    }

    /// The `$exception` for a MetricKit crash diagnostic. Only constant text travels: the
    /// exception or signal name and, for an Objective-C exception, its format string. The
    /// composed message and the termination reason can hold personal data and are dropped.
    public static func crash(frames: [TelemetryStackFrame], exceptionType: Int?, signal: Int?,
                             objcExceptionName: String?, objcFormatString: String?,
                             appVersion: String) -> TelemetryException {
        if let objcExceptionName, !objcExceptionName.isEmpty {
            return TelemetryException(type: objcExceptionName, value: objcFormatString ?? "", frames: frames,
                                      handled: false, crashAppVersion: appVersion)
        }
        let parts = [exceptionType.map(machExceptionName), signal.map(signalName)].compactMap { $0 }
        return TelemetryException(type: parts.isEmpty ? "Crash" : parts.joined(separator: " / "),
                                  value: "", frames: frames, handled: false, crashAppVersion: appVersion)
    }

    /// The `$exception` for a MetricKit hang diagnostic. The duration is bucketed.
    public static func hang(frames: [TelemetryStackFrame], seconds: Double, appVersion: String) -> TelemetryException {
        let bucket = switch seconds {
        case ..<2: "under 2 s"
        case ..<5: "2 to 5 s"
        case ..<10: "5 to 10 s"
        default: "over 10 s"
        }
        return TelemetryException(type: "AppHang", value: "Main thread unresponsive \(bucket)", frames: frames,
                                  handled: true, crashAppVersion: appVersion)
    }

    static func machExceptionName(_ code: Int) -> String {
        switch code {
        case 1: "EXC_BAD_ACCESS"
        case 2: "EXC_BAD_INSTRUCTION"
        case 3: "EXC_ARITHMETIC"
        case 4: "EXC_EMULATION"
        case 5: "EXC_SOFTWARE"
        case 6: "EXC_BREAKPOINT"
        case 10: "EXC_CRASH"
        case 11: "EXC_RESOURCE"
        case 12: "EXC_GUARD"
        default: "EXC_\(code)"
        }
    }

    static func signalName(_ number: Int) -> String {
        switch number {
        case 4: "SIGILL"
        case 5: "SIGTRAP"
        case 6: "SIGABRT"
        case 8: "SIGFPE"
        case 9: "SIGKILL"
        case 10: "SIGBUS"
        case 11: "SIGSEGV"
        case 13: "SIGPIPE"
        default: "SIG\(number)"
        }
    }

    private static func unsigned(_ value: Any?) -> UInt64? {
        if let number = value as? NSNumber { return number.uint64Value }
        if let int = value as? Int, int >= 0 { return UInt64(int) }
        if let double = value as? Double, double >= 0 { return UInt64(double) }
        return nil
    }

    private static func uuid(_ raw: String) -> String? {
        UUID(uuidString: raw)?.uuidString
    }
}

/// What an uncaught Objective-C exception leaves on disk for the next launch. Written from the
/// uncaught-exception handler, before the process ends; read and deleted at the next start.
public struct ExceptionMarker: Codable, Equatable, Sendable {
    public var name: String
    public var symbols: [String]
    public var appVersion: String
    public var at: Double

    /// The exception's reason is composed text and is never written.
    public init(name: String, symbols: [String], appVersion: String, at: Date) {
        self.name = name
        self.symbols = Array(symbols.prefix(64))
        self.appVersion = appVersion
        self.at = at.timeIntervalSince1970
    }

    public func write(to url: URL) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    /// The marker left by the last run, removed as it is read so it is reported once.
    public static func take(from url: URL) -> ExceptionMarker? {
        defer { try? FileManager.default.removeItem(at: url) }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(ExceptionMarker.self, from: data)
    }

    public func exception(appModules: Set<String>) -> TelemetryException {
        TelemetryException(type: name, value: "", frames: symbols.compactMap { Self.frame($0, appModules: appModules) },
                           handled: false, crashAppVersion: appVersion)
    }

    /// One line of `callStackSymbols`, such as
    /// `3   Vapor   0x0000000100a1b2c3 $s5Vapor3fooyyF + 123`.
    static func frame(_ line: String, appModules: Set<String>) -> TelemetryStackFrame? {
        let fields = line.split(separator: " ", omittingEmptySubsequences: true)
        guard fields.count >= 4, Int(fields[0]) != nil, fields[2].hasPrefix("0x") else { return nil }
        let module = String(fields[1])
        var symbol = fields[3...].joined(separator: " ")
        if let plus = symbol.range(of: " + ", options: .backwards) { symbol = String(symbol[..<plus.lowerBound]) }
        return TelemetryStackFrame(module: module, function: symbol, inApp: appModules.contains(module))
    }
}
