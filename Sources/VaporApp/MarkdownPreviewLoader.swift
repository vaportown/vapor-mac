// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Darwin
import Foundation
import VaporUI

// spec[impl markdown.remote.no-fetch]
enum MarkdownPreviewLoader {
    @MainActor static let shared = MarkdownLinkPreviews { request in
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: load(request))
            }
        }
    }

    struct Command: Equatable {
        let path: String
        let arguments: [String]
    }

    /// Let each installed client use its own sign-in. Neither the Markdown
    /// nor the working directory can select a binary, host, or HTTP method.
    static func command(_ request: MarkdownLinkRequest,
                        executable: (String) -> Bool = FileManager.default.isExecutableFile(atPath:),
                        resolve: (String) -> String? = publicAddress) -> Command? {
        func client(_ name: String, host: String, endpoint: String) -> Command? {
            for prefix in ["/opt/homebrew/bin/", "/usr/local/bin/", "/opt/local/bin/"] where executable(prefix + name) {
                return Command(path: prefix + name, arguments: ["api", "--hostname", host, "--method", "GET", endpoint])
            }
            return nil
        }
        let url: String
        var options = ["--disable", "--silent", "--fail", "--proto", "=https", "--max-time", "5",
                       "--max-filesize", String(request.limit), "--globoff"]
        switch request.source {
        case .github(let path):
            if let gh = client("gh", host: "github.com", endpoint: path) { return gh }
            url = "https://api.github.com/" + path
        case .gitlab(let path):
            if let glab = client("glab", host: "gitlab.com", endpoint: path) { return glab }
            url = "https://gitlab.com/api/v4/" + path
        case .publicAPI(let api):
            url = api.absoluteString
        case .favicon(let host):
            // Bind this one request to a public address. Keep TLS hostname
            // verification, bypass proxy settings, and never follow a redirect.
            guard let address = resolve(host) else { return nil }
            options += ["--noproxy", "*", "--resolve", "\(host):443:\(address)"]
            url = "https://\(host)/favicon.ico"
        }
        return Command(path: "/usr/bin/curl", arguments: options + ["--", url])
    }

    /// Skip sites without a public IPv4 address. A missing icon keeps the
    /// local globe and has no effect on opening the original URL.
    private static func publicAddress(_ host: String) -> String? {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let result else { return nil }
        defer { freeaddrinfo(result) }
        guard let address = result.pointee.ai_addr else { return nil }
        let bytes = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
            $0.pointee.sin_addr.s_addr.bigEndian
        }
        let parts = [bytes >> 24, (bytes >> 16) & 255, (bytes >> 8) & 255, bytes & 255]
        return isPublic(parts[0], parts[1], parts[2]) ? parts.map(String.init).joined(separator: ".") : nil
    }

    static func isPublic(_ first: UInt32, _ second: UInt32, _ third: UInt32) -> Bool {
        switch (first, second, third) {
        case (0, _, _), (10, _, _), (100, 64...127, _), (127, _, _), (169, 254, _), (172, 16...31, _),
             (192, 0, 0), (192, 0, 2), (192, 88, 99), (192, 168, _), (198, 18...19, _),
             (198, 51, 100), (203, 0, 113), (224..., _, _):
            false
        default: true
        }
    }

    static func load(_ request: MarkdownLinkRequest) -> Data? {
        guard let command = command(request) else { return nil }
        let pipe = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command.path)
        process.arguments = command.arguments
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.environment = [
            "HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin", "NO_COLOR": "1",
            "GH_PROMPT_DISABLED": "1", "GIT_TERMINAL_PROMPT": "0", "GLAB_PROMPT_DISABLED": "1",
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        do {
            try process.run()
            DispatchQueue.global().asyncAfter(deadline: .now() + 6, execute: timeout)
            defer {
                timeout.cancel()
                if process.isRunning { process.terminate() }
                try? pipe.fileHandleForReading.close()
            }
            var data = Data()
            while let chunk = try pipe.fileHandleForReading.read(upToCount: 16_384), !chunk.isEmpty {
                guard data.count + chunk.count <= request.limit else { return nil }
                data.append(chunk)
            }
            process.waitUntilExit()
            return process.terminationStatus == 0 ? data : nil
        } catch {
            return nil
        }
    }
}
