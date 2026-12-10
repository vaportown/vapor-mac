// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Foundation
import Security
import VaporMacCore

/// How far an in-app Rex install has got.
enum RexInstallPhase: Equatable {
    case idle
    case checking
    case downloading(version: String, fraction: Double?)
    case verifying
    case installing
    case failed(String)

    var isRunning: Bool {
        switch self {
        case .checking, .downloading, .verifying, .installing: return true
        case .idle, .failed: return false
        }
    }

    var label: String {
        switch self {
        case .idle: return "Install Rex"
        case .checking: return "Finding Rex…"
        case .downloading(let version, let fraction):
            if let fraction { return "Downloading Rex \(version)… \(Int(fraction * 100))%" }
            return "Downloading Rex \(version)…"
        case .verifying: return "Checking signature…"
        case .installing: return "Installing…"
        case .failed: return "Try Again"
        }
    }
}

/// Downloads Rex from Superlogical, checks it, and puts it in /Applications, where vapord
/// looks for it. Nothing reaches /Applications until the disk image matches Rex's own
/// EdDSA update key and the app inside carries Superlogical's code signature. An existing
/// Rex is never replaced: Rex updates itself.
enum RexInstaller {
    /// Where Rex is installed in a place vapord finds it: /Applications, or a `rex` command
    /// on the PATH a login shell sees. A copy elsewhere, such as Downloads, doesn't count.
    static func installedURL() -> URL? {
        let standard = URL(fileURLWithPath: RexDistribution.applicationPath)
        if FileManager.default.fileExists(atPath: standard.path) { return standard }
        return rexOnPath()
    }

    /// GUI apps get a short PATH, so this also looks where command-line installs put `rex`.
    private static func rexOnPath() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var dirs = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        dirs += ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/bin", "\(home)/.cargo/bin"]
        for dir in dirs where !dir.isEmpty {
            let candidate = URL(fileURLWithPath: dir).appendingPathComponent("rex")
            if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        }
        return nil
    }

    static func installedVersion(at url: URL) -> String? {
        guard url.pathExtension == "app" else { return nil }
        return Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }

    static func open(_ url: URL) {
        guard url.pathExtension == "app" else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: config)
    }

    /// Installs the newest stable Rex and returns where it went.
    static func install(session: URLSession = .shared,
                        progress: @escaping @MainActor (RexInstallPhase) -> Void) async throws -> URL {
        let destination = URL(fileURLWithPath: RexDistribution.applicationPath)
        if FileManager.default.fileExists(atPath: destination.path) { return destination }

        await progress(.checking)
        let (feed, feedResponse) = try await session.data(from: RexDistribution.appcastURL)
        guard let finalURL = feedResponse.url, RexDistribution.isAllowed(finalURL),
              (feedResponse as? HTTPURLResponse)?.statusCode == 200
        else { throw RexInstallError.feedUnreadable }
        var arm64 = false
        #if arch(arm64)
        arm64 = true
        #endif
        guard let release = RexAppcast.newestInstallable(
            RexAppcast.releases(in: feed), os: ProcessInfo.processInfo.operatingSystemVersion, isArm64: arm64)
        else { throw RexInstallError.noCompatibleRelease }

        await progress(.downloading(version: release.shortVersion, fraction: 0))
        let tracker = DownloadProgress { fraction in
            Task { @MainActor in progress(.downloading(version: release.shortVersion, fraction: fraction)) }
        }
        let (downloaded, response) = try await session.download(from: release.url, delegate: tracker)
        // The download is ours to remove on every path, including the early refusals.
        defer { try? FileManager.default.removeItem(at: downloaded) }
        guard let landed = response.url, RexDistribution.isAllowed(landed) else {
            throw RexInstallError.untrustedLocation
        }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw RexInstallError.failed("Rex’s download server answered with an error. Try again shortly.")
        }

        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("vapor-rex-install-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let dmg = work.appendingPathComponent("Rex.dmg")
        try FileManager.default.copyItem(at: downloaded, to: dmg)

        await progress(.verifying)
        try RexAppcast.verify(try Data(contentsOf: dmg, options: .mappedIfSafe), release: release)

        await progress(.installing)
        return try await Task.detached(priority: .userInitiated) {
            try copyApp(fromImage: dmg, work: work, to: destination)
        }.value
    }

    private static func copyApp(fromImage dmg: URL, work: URL, to destination: URL) throws -> URL {
        let mount = work.appendingPathComponent("mount", isDirectory: true)
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        let attach = run("/usr/bin/hdiutil", ["attach", dmg.path, "-nobrowse", "-readonly", "-noautoopen",
                                              "-mountpoint", mount.path], timeout: 120)
        guard attach.status == 0 else {
            _ = run("/usr/bin/hdiutil", ["detach", mount.path, "-force", "-quiet"], timeout: 30)
            throw RexInstallError.failed("Couldn’t open the Rex disk image.")
        }
        defer {
            // Spotlight can hold a fresh volume for a moment; force it if a plain detach fails.
            if run("/usr/bin/hdiutil", ["detach", mount.path, "-quiet"], timeout: 30).status != 0 {
                _ = run("/usr/bin/hdiutil", ["detach", mount.path, "-force", "-quiet"], timeout: 30)
            }
        }

        let source = mount.appendingPathComponent("Rex.app")
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw RexInstallError.failed("The Rex disk image had no Rex app in it.")
        }
        try checkSignature(of: source)

        let applications = destination.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: applications.path) else {
            // Leave the person with the image open in Finder so they can drag Rex across.
            let kept = FileManager.default.temporaryDirectory.appendingPathComponent("Rex-\(UUID().uuidString).dmg")
            try? FileManager.default.copyItem(at: dmg, to: kept)
            NSWorkspace.shared.open(kept)
            throw RexInstallError.applicationsNotWritable
        }
        // Copy beside the destination, check the copy, then move it into place in one step.
        let staging = applications.appendingPathComponent(".Rex-\(UUID().uuidString).app")
        let copy = run("/usr/bin/ditto", [source.path, staging.path], timeout: 300)
        guard copy.status == 0 else {
            try? FileManager.default.removeItem(at: staging)
            throw RexInstallError.failed("Couldn’t copy Rex to Applications.")
        }
        do {
            try checkSignature(of: staging)
            if FileManager.default.fileExists(atPath: destination.path) {
                try? FileManager.default.removeItem(at: staging)
                return destination
            }
            try FileManager.default.moveItem(at: staging, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
        return destination
    }

    /// Accepts only an app signed by Superlogical's Developer ID with Rex's identifier,
    /// checked strictly across every nested helper.
    static func checkSignature(of app: URL) throws {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(RexDistribution.codeRequirement as CFString, [], &requirement) == errSecSuccess,
              let requirement
        else { throw RexInstallError.appSignatureInvalid }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
            .union(.enforceRevocationChecks)
        guard SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else {
            throw RexInstallError.appSignatureInvalid
        }
    }

    /// Runs a tool and gives up after `timeout` seconds, so a stuck disk image can't leave
    /// the install running forever.
    private static func run(_ executable: String, _ arguments: [String],
                            timeout: TimeInterval) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        // hdiutil would wait for a license answer on stdin; there is none to give.
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch { return (-1, error.localizedDescription) }
        let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
        defer { deadline.cancel() }
        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        process.waitUntilExit()
        return (process.terminationStatus, output)
    }

    /// Reports download progress by watching the task's own progress; the async download
    /// API does not deliver per-chunk delegate calls.
    private final class DownloadProgress: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let report: @Sendable (Double) -> Void
        private let lock = NSLock()
        private var observation: NSKeyValueObservation?
        private var lastPercent = -1

        init(report: @escaping @Sendable (Double) -> Void) { self.report = report }

        func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
            let observation = task.progress.observe(\.fractionCompleted) { [weak self] progress, _ in
                self?.update(progress.fractionCompleted)
            }
            lock.withLock { self.observation = observation }
        }

        private func update(_ fraction: Double) {
            let percent = Int(fraction * 100)
            let changed: Bool = lock.withLock {
                guard percent > lastPercent else { return false }
                lastPercent = percent
                return true
            }
            if changed { report(Double(percent) / 100) }
        }
    }
}
