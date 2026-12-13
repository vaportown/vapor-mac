// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Darwin
import Foundation
import Security

/// spec[ref session.attachment.verified]
/// Resolve the worker once on the preview task. A packaged app pins the code
/// directory hash of each signed slice. An unbundled build can run only itself.
struct PDFRenderer: Sendable {
    let executable: URL
    let hashes: String

    static let installed: Self? = {
        var process: SecCode?
        var code: SecStaticCode?
        guard let executable = Bundle.main.executableURL,
              SecCodeCopySelf([], &process) == errSecSuccess, let process,
              SecCodeCheckValidity(process, [], nil) == errSecSuccess,
              SecCodeCopyStaticCode(process, [], &code) == errSecSuccess, let code else { return nil }
        if Bundle.main.bundleURL.pathExtension != "app" {
            guard executable.lastPathComponent == "Vapor", let hash = codeHash(code) else { return nil }
            return Self(executable: executable, hashes: hash)
        }
        guard let info = signingInfo(code)?[kSecCodeInfoPList as String] as? [String: Any],
              let hashes = info["VaporPDFRendererHashes"] as? String else { return nil }
        return Self(executable: executable.deletingLastPathComponent().appendingPathComponent("VaporPDFRenderer"),
                    hashes: hashes)
    }()

    private static func signingInfo(_ code: SecStaticCode) -> [String: Any]? {
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, [], &info) == errSecSuccess else { return nil }
        return info as? [String: Any]
    }

    static func codeHash(_ code: SecStaticCode) -> String? {
        let hash = signingInfo(code)?[kSecCodeInfoUnique as String] as? Data
        return hash?.map { String(format: "%02x", $0) }.joined()
    }

    func prepare() -> (program: String, requirement: SecRequirement)? {
        let values = hashes.components(separatedBy: " ")
        guard (1...2).contains(values.count),
              values.allSatisfy({ $0.utf8.count == 40 && $0.allSatisfy { $0.isASCII && $0.isHexDigit } }) else { return nil }
        let expression = values.map { "cdhash H\"\($0)\"" }.joined(separator: " or ")
        var requirement: SecRequirement?
        var code: SecStaticCode?
        // Seatbelt matches the kernel path. Resolve the directory before
        // validation, without following any replacement of the last component.
        guard let folder = realpath(executable.deletingLastPathComponent().path, nil) else { return nil }
        defer { free(folder) }
        let program = (String(cString: folder) as NSString).appendingPathComponent(executable.lastPathComponent)
        var status = stat()
        guard lstat(program, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
              SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCreateWithPath(URL(fileURLWithPath: program) as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess else { return nil }
        return (program, requirement)
    }

    // A path may be replaced between checking it and sandbox-exec starting
    // the program. Bind the ready byte to the running code before any input.
    static func accepts(_ pid: pid_t, requirement: SecRequirement) -> Bool {
        var process: SecCode?
        let attributes = [kSecGuestAttributePid as String: pid] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &process) == errSecSuccess, let process else { return false }
        return SecCodeCheckValidity(process, [], requirement) == errSecSuccess
    }
}
