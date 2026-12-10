// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if canImport(MetricKit) && (os(macOS) || os(iOS))
import Foundation
import MetricKit

/// Collects crash and hang diagnostics from MetricKit, which delivers them on the launch after
/// they happen, and the marker an uncaught Objective-C exception leaves. Each becomes a
/// scrubbed `$exception`; the caller decides whether it may be sent.
public final class CrashCollector: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    public typealias Sink = @Sendable (TelemetryException) -> Void

    private let sink: Sink
    private let appModules: Set<String>
    private let markerURL: URL
    private var reportTask: Task<Void, Never>?
    /// Keeps the macOS 27 / iOS 27 manager alive while its report sequence is read.
    private var manager: AnyObject?

    public init(appModules: Set<String>, markerURL: URL, sink: @escaping Sink) {
        self.appModules = appModules
        self.markerURL = markerURL
        self.sink = sink
    }

    /// The default marker location in the app's caches folder.
    public static func defaultMarkerURL(appFolder: String) -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent(appFolder, isDirectory: true).appendingPathComponent("exception-marker.json")
    }

    public func start() {
        // An exception marker from the previous run goes first, so a MetricKit report of the
        // same crash can be recognised and skipped.
        var markerName: String?
        if let marker = ExceptionMarker.take(from: markerURL) {
            markerName = marker.name
            sink(marker.exception(appModules: appModules))
        }
        skipException = markerName
        installExceptionHandler()
        #if compiler(>=6.4)
        if #available(macOS 27.0, iOS 27.0, *) {
            let manager = MetricManager()
            self.manager = manager
            reportTask = Task { [weak self] in
                for await report in manager.diagnosticReports {
                    guard let self else { return }
                    self.handle(report)
                }
            }
            return
        }
        #endif
        MXMetricManager.shared.add(self)
    }

    public func stop() {
        reportTask?.cancel()
        reportTask = nil
        manager = nil
        MXMetricManager.shared.remove(self)
    }

    private var skipException: String?

    // MARK: - MXMetricManager (macOS 14 to 26, iOS 17 to 26)

    public func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            for crash in payload.crashDiagnostics ?? [] {
                let name = crash.exceptionReason?.exceptionName
                if let name, name == skipException { skipException = nil; continue }
                let frames = CrashReport.frames(callStackTreeJSON: crash.callStackTree.jsonRepresentation(), appModules: appModules)
                sink(CrashReport.crash(frames: frames, exceptionType: crash.exceptionType?.intValue,
                                       signal: crash.signal?.intValue, objcExceptionName: name,
                                       objcFormatString: crash.exceptionReason?.formatString,
                                       appVersion: crash.applicationVersion))
            }
            for hang in payload.hangDiagnostics ?? [] {
                let frames = CrashReport.frames(callStackTreeJSON: hang.callStackTree.jsonRepresentation(), appModules: appModules)
                let seconds = hang.hangDuration.converted(to: .seconds).value
                sink(CrashReport.hang(frames: frames, seconds: seconds, appVersion: hang.applicationVersion))
            }
        }
    }

    // MARK: - MetricManager (macOS 27, iOS 27)

    #if compiler(>=6.4)
    @available(macOS 27.0, iOS 27.0, *)
    private func handle(_ report: DiagnosticReport) {
        let version = report.environment.applicationVersion
        switch report.result {
        case .crash(let crash):
            let name = crash.exceptionReason?.exceptionName
            if let name, name == skipException { skipException = nil; return }
            sink(CrashReport.crash(frames: frames(crash.callStackTree), exceptionType: crash.exceptionType,
                                   signal: crash.signal, objcExceptionName: name,
                                   objcFormatString: crash.exceptionReason?.formatString, appVersion: version))
        case .hang(let hang):
            sink(CrashReport.hang(frames: frames(hang.callStackTree),
                                  seconds: hang.hangDuration.converted(to: .seconds).value, appVersion: version))
        default:
            break
        }
    }

    @available(macOS 27.0, iOS 27.0, *)
    private func frames(_ tree: CallStackTree) -> [TelemetryStackFrame] {
        let thread = tree.callStackThreads.first { $0.threadAttributed == true } ?? tree.callStackThreads.first
        guard var frame = thread?.rootFrames.first else { return [] }
        var frames: [TelemetryStackFrame] = []
        while frames.count < 64 {
            let name = frame.binaryName(from: tree).map(TelemetryScrubber.moduleName)
            frames.append(TelemetryStackFrame(module: name, function: nil, offset: frame.offsetIntoBinaryTextSegment,
                                              binaryUUID: frame.binaryUUID?.uuidString,
                                              inApp: name.map(appModules.contains) ?? false))
            guard let next = frame.subFrames.first else { break }
            frame = next
        }
        return frames
    }
    #endif

    // MARK: - Uncaught Objective-C exceptions

    private func installExceptionHandler() {
        exceptionMarkerPath = markerURL
        exceptionAppVersion = VaporMacVersion.current
        exceptionPreviousHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler { exception in
            if let url = exceptionMarkerPath {
                ExceptionMarker(name: exception.name.rawValue, symbols: exception.callStackSymbols, appVersion: exceptionAppVersion,
                                at: Date()).write(to: url)
            }
            exceptionPreviousHandler?(exception)
        }
    }
}

// The handler is a C function and cannot capture, so its settings live here. Written once
// at start, before the handler is installed.
nonisolated(unsafe) private var exceptionMarkerPath: URL?
nonisolated(unsafe) private var exceptionAppVersion = ""
nonisolated(unsafe) private var exceptionPreviousHandler: (@convention(c) (NSException) -> Void)?
#endif
